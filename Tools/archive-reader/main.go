// Texel's streaming reader for Files imports. Each attempt gets an empty staging directory.
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"errors"
	"fmt"
	"hash/crc32"
	"io"
	"io/fs"
	"os"
	"path"
	"strings"

	"github.com/bodgit/sevenzip"
	"github.com/nwaples/rardecode/v2"
	"github.com/yeka/zip"
)

var passwordRequired = errors.New("password required or incorrect")

type destination struct {
	root      *os.Root
	remaining int64
	entries   int
}

func (d *destination) write(name string, mode fs.FileMode, r io.Reader) error {
	d.entries++
	if d.entries > 100000 {
		return errors.New("archive contains too many entries")
	}
	name = strings.TrimSuffix(strings.ReplaceAll(name, "\\", "/"), "/")
	// bsdtar preserves "." components, including an explicit entry for the archive root.
	// Keep all other components for the normal relative-path validation below.
	parts := strings.Split(name, "/")
	relative := parts[:0]
	for _, part := range parts {
		if part != "." {
			relative = append(relative, part)
		}
	}
	if len(relative) == 0 && mode.IsDir() {
		return nil
	}
	name = strings.Join(relative, "/")
	if !fs.ValidPath(name) || strings.Contains(name, ":") {
		return fmt.Errorf("invalid archive path %q", name)
	}
	if mode.IsDir() {
		return d.root.MkdirAll(name, 0700)
	}
	if !mode.IsRegular() {
		return fmt.Errorf("unsupported archive entry %q", name)
	}
	if err := d.root.MkdirAll(path.Dir(name), 0700); err != nil {
		return err
	}
	out, err := d.root.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	n, readErr := io.Copy(out, io.LimitReader(r, d.remaining+1))
	closeErr := out.Close()
	d.remaining -= n
	if d.remaining < 0 {
		return errors.New("expanded archive exceeds the import limit")
	}
	if readErr != nil {
		return readErr
	}
	return closeErr
}

func unpack(source, kind, folder, password string) error {
	root, err := os.OpenRoot(folder)
	if err != nil {
		return err
	}
	defer root.Close()
	d := destination{root: root, remaining: 32 << 30}
	switch kind {
	case "zip":
		archive, err := zip.OpenReader(source)
		if err != nil {
			return err
		}
		defer archive.Close()
		for _, f := range archive.File {
			if f.IsEncrypted() {
				if password == "" {
					return passwordRequired
				}
				f.SetPassword(password)
				// Authenticate while streaming. A failing attempt is discarded in its entirety.
				f.DeferAuth = true
			}
			r, err := f.Open()
			if err == nil {
				err = d.write(f.Name, f.Mode(), r)
				r.Close()
			}
			if err != nil {
				if f.IsEncrypted() && !errors.Is(err, fs.ErrPermission) {
					var pathErr *fs.PathError
					if !errors.As(err, &pathErr) {
						return fmt.Errorf("%w (%v)", passwordRequired, err)
					}
				}
				return err
			}
		}
	case "sevenZip":
		archive, err := sevenzip.OpenReaderWithPassword(source, password)
		if err != nil {
			return sevenZipError(err)
		}
		defer archive.Close()
		for _, f := range archive.File {
			r, err := f.Open()
			if err == nil {
				checksum := crc32.NewIEEE()
				err = d.write(f.Name, f.Mode(), io.TeeReader(r, checksum))
				closeErr := r.Close()
				if err == nil {
					err = closeErr
				}
				if err == nil && f.CRC32 != 0 && f.CRC32 != checksum.Sum32() {
					// Stored encrypted streams can decrypt to arbitrary bytes without a decompression error.
					return fmt.Errorf("%w or damaged 7z data", passwordRequired)
				}
			}
			if err != nil {
				return sevenZipError(err)
			}
		}
	case "rar":
		// Open only the selected file. The decoder must not open external volumes by names from the archive.
		file, err := os.Open(source)
		if err != nil {
			return err
		}
		defer file.Close()
		opts := []rardecode.Option{rardecode.MaxDictionarySize(128 << 20)}
		if password != "" {
			opts = append(opts, rardecode.Password(password))
		}
		archive, err := rardecode.NewReader(file, opts...)
		if err != nil {
			return rarError(err, source, password)
		}
		for {
			f, err := archive.Next()
			if errors.Is(err, io.EOF) {
				break
			}
			if err != nil {
				return rarError(err, source, password)
			}
			if f.Encrypted && password == "" {
				return passwordRequired
			}
			if err := d.write(f.Name, f.Mode(), archive); err != nil {
				if f.Encrypted && errors.Is(err, rardecode.ErrBadFileChecksum) {
					return passwordRequired
				}
				return rarError(err, source, password)
			}
		}
	default:
		return errors.New("unknown archive format")
	}
	return nil
}
func sevenZipError(err error) error {
	var encrypted *sevenzip.ReadError
	if errors.As(err, &encrypted) && encrypted.Encrypted {
		return passwordRequired
	}
	return err
}
func rarError(err error, source, password string) error {
	// RAR4 has no password verifier for encrypted headers. A wrong key can surface
	// as EOF or an invalid header before a FileHeader is available.
	if password != "" {
		var ioError *fs.PathError
		if !errors.As(err, &ioError) {
			if file, openErr := os.Open(source); openErr == nil {
				defer file.Close()
				reader, probe := rardecode.NewReader(file, rardecode.MaxDictionarySize(128<<20))
				if probe == nil {
					_, probe = reader.Next()
				}
				if errors.Is(probe, rardecode.ErrArchiveEncrypted) {
					return passwordRequired
				}
			}
		}
	}
	if errors.Is(err, rardecode.ErrBadPassword) || errors.Is(err, rardecode.ErrArchiveEncrypted) || errors.Is(err, rardecode.ErrArchivedFileEncrypted) {
		return passwordRequired
	}
	return err
}

//export texel_extract_archive
func texel_extract_archive(source, kind, folder, password *C.char, detail **C.char) C.int {
	err := unpack(C.GoString(source), C.GoString(kind), C.GoString(folder), C.GoString(password))
	if err == nil {
		return 0
	}
	if errors.Is(err, passwordRequired) {
		return 1
	}
	*detail = C.CString(err.Error())
	return 2
}
func main() {}
