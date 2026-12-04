import Foundation
import OpenGLES

extension RetroEnv {
    static let setHWRender: UInt32 = 14
}

/// The OpenGL ES 3 context and offscreen framebuffer for a libretro core that renders with OpenGL ES
/// (Play!). Vulkan cores go through HardwareRender/TexelHardwareRender.c instead.
/// Everything here runs on the emulation thread. Frames are read back, so they follow the software cores' path.
final class OpenGLRenderContext {
    /// The one live context, for the C callbacks the core is handed.
    static var current: OpenGLRenderContext?

    static let maxWidth: GLsizei = 1920
    static let maxHeight: GLsizei = 1440

    // `struct retro_hw_render_callback`, at the offsets it has on 64-bit platforms.
    private static let contextTypeOffset = 0
    private static let contextResetOffset = 8
    private static let getCurrentFramebufferOffset = 16
    private static let getProcAddressOffset = 24
    private static let contextDestroyOffset = 48

    /// The hooks a core left in its SET_HW_RENDER request.
    struct Hooks {
        var contextReset: (@convention(c) () -> Void)?
        var contextDestroy: (@convention(c) () -> Void)?
    }

    /// Answers RETRO_ENVIRONMENT_SET_HW_RENDER when the core wants OpenGL ES (context types 2, 4 and 5).
    /// Returns nil for any other API, which leaves the request to the Vulkan path.
    static func adopt(_ request: UnsafeMutableRawPointer) -> Hooks? {
        let type = request.load(fromByteOffset: contextTypeOffset, as: UInt32.self)
        guard type == 2 || type == 4 || type == 5 else { return nil }
        let hooks = Hooks(
            contextReset: request.load(fromByteOffset: contextResetOffset, as: (@convention(c) () -> Void)?.self),
            contextDestroy: request.load(fromByteOffset: contextDestroyOffset, as: (@convention(c) () -> Void)?.self))
        request.storeBytes(of: currentFramebuffer, toByteOffset: getCurrentFramebufferOffset, as: (@convention(c) () -> UInt).self)
        request.storeBytes(of: procAddress, toByteOffset: getProcAddressOffset, as: (@convention(c) (UnsafePointer<CChar>?) -> UnsafeRawPointer?).self)
        return hooks
    }

    private static let currentFramebuffer: @convention(c) () -> UInt = {
        UInt(OpenGLRenderContext.current?.framebuffer ?? 0)
    }
    private static let procAddress: @convention(c) (UnsafePointer<CChar>?) -> UnsafeRawPointer? = { name in
        guard let name else { return nil }
        // RTLD_DEFAULT
        return UnsafeRawPointer(dlsym(UnsafeMutableRawPointer(bitPattern: -2), name))
    }

    private let context: EAGLContext
    private(set) var framebuffer: GLuint = 0
    private var colorTexture: GLuint = 0
    private var depthBuffer: GLuint = 0
    private var readback = [UInt8]()

    init?() {
        guard let context = EAGLContext(api: .openGLES3) else { return nil }
        self.context = context
        EAGLContext.setCurrent(context)

        glGenFramebuffers(1, &framebuffer)
        glBindFramebuffer(GLenum(GL_FRAMEBUFFER), framebuffer)
        glGenTextures(1, &colorTexture)
        glBindTexture(GLenum(GL_TEXTURE_2D), colorTexture)
        glTexImage2D(GLenum(GL_TEXTURE_2D), 0, GL_RGBA8, Self.maxWidth, Self.maxHeight, 0, GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), nil)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MIN_FILTER), GL_NEAREST)
        glTexParameteri(GLenum(GL_TEXTURE_2D), GLenum(GL_TEXTURE_MAG_FILTER), GL_NEAREST)
        glFramebufferTexture2D(GLenum(GL_FRAMEBUFFER), GLenum(GL_COLOR_ATTACHMENT0), GLenum(GL_TEXTURE_2D), colorTexture, 0)
        glGenRenderbuffers(1, &depthBuffer)
        glBindRenderbuffer(GLenum(GL_RENDERBUFFER), depthBuffer)
        glRenderbufferStorage(GLenum(GL_RENDERBUFFER), GLenum(GL_DEPTH24_STENCIL8), Self.maxWidth, Self.maxHeight)
        glFramebufferRenderbuffer(GLenum(GL_FRAMEBUFFER), GLenum(GL_DEPTH_STENCIL_ATTACHMENT), GLenum(GL_RENDERBUFFER), depthBuffer)
        guard glCheckFramebufferStatus(GLenum(GL_FRAMEBUFFER)) == GLenum(GL_FRAMEBUFFER_COMPLETE) else {
            EAGLContext.setCurrent(nil)
            return nil
        }
        glClearColor(0, 0, 0, 1)
        glClear(GLbitfield(GL_COLOR_BUFFER_BIT))
        Self.current = self
    }

    /// RGBA8 is a required ES 3 read format for this color attachment. Rows arrive bottom first.
    func readFrame(width: Int, height: Int, body: (UnsafeRawPointer, _ width: Int, _ height: Int) -> Void) {
        let width = min(width, Int(Self.maxWidth)), height = min(height, Int(Self.maxHeight))
        if readback.count != width * height * 4 { readback = [UInt8](repeating: 0, count: width * height * 4) }
        var previous: GLint = 0
        glGetIntegerv(GLenum(GL_READ_FRAMEBUFFER_BINDING), &previous)
        glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), framebuffer)
        defer { glBindFramebuffer(GLenum(GL_READ_FRAMEBUFFER), GLuint(previous)) }
        glPixelStorei(GLenum(GL_PACK_ALIGNMENT), 1)
        readback.withUnsafeMutableBytes {
            glReadPixels(0, 0, GLsizei(width), GLsizei(height), GLenum(GL_RGBA), GLenum(GL_UNSIGNED_BYTE), $0.baseAddress)
        }
        readback.withUnsafeBytes { body($0.baseAddress!, width, height) }
    }

    func tearDown() {
        if Self.current === self { Self.current = nil }
        glDeleteFramebuffers(1, &framebuffer)
        glDeleteTextures(1, &colorTexture)
        glDeleteRenderbuffers(1, &depthBuffer)
        EAGLContext.setCurrent(nil)
    }
}
