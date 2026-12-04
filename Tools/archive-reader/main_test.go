package main

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/yeka/zip"
)

func TestEncryptedZIPRoundTrip(t *testing.T) {
	cases := map[string]zip.EncryptionMethod{
		"ZipCrypto": zip.StandardEncryption, "AES128": zip.AES128Encryption, "AES256": zip.AES256Encryption,
	}
	for name, method := range cases {
		t.Run(name, func(t *testing.T) {
			archive := filepath.Join(t.TempDir(), "test.zip")
			file, err := os.Create(archive)
			if err != nil {
				t.Fatal(err)
			}
			w := zip.NewWriter(file)
			root := &zip.FileHeader{Name: "./"}
			root.SetMode(os.ModeDir | 0755)
			if _, err := w.CreateHeader(root); err != nil {
				t.Fatal(err)
			}
			member, err := w.Encrypt("./folder/./own.txt", "correct", method)
			if err != nil {
				t.Fatal(err)
			}
			const contents = "Texel archive reader test"
			if _, err = member.Write([]byte(contents)); err != nil {
				t.Fatal(err)
			}
			if err = w.Close(); err != nil {
				t.Fatal(err)
			}
			if err = file.Close(); err != nil {
				t.Fatal(err)
			}
			for _, password := range []string{"", "wrong"} {
				if err := unpack(archive, "zip", t.TempDir(), password); !errors.Is(err, passwordRequired) {
					t.Fatalf("expected password prompt, got %v", err)
				}
			}
			out := t.TempDir()
			if err := unpack(archive, "zip", out, "correct"); err != nil {
				t.Fatal(err)
			}
			read, err := os.ReadFile(filepath.Join(out, "folder", "own.txt"))
			if err != nil || string(read) != contents {
				t.Fatalf("output mismatch: %v", err)
			}
		})
	}
}
