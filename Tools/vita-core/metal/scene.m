// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "scene.h"
#include "textures.h"
#include "../shader/gxp_compiler.h"
#include "../guest_memory.h"
#include <math.h>
#include <stdlib.h>
#include <string.h>

@interface TVShader : NSObject {
@public
    struct vita_msl_shader info;
    struct vita_patched_shader patch;
    id<MTLFunction> function;
}
@end
@implementation TVShader
@end

@interface TVRenderer : NSObject {
@public
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLCommandBuffer> commands;
    id<MTLRenderCommandEncoder> encoder;
    id<MTLTexture> color, depth;
    id<MTLBuffer> readback;
    BOOL copyOnGPU;
    id<MTLLibrary> surfaceCopy;
    NSUInteger samples;
    NSCache *shaders, *pipelines, *depthStates;
    TVTextureCache *textureCache;
}
@end
@implementation TVRenderer
@end

static int failure(char *error, size_t n, NSString *why)
{
    snprintf(error,n,"Vita Metal renderer: %.155s",why.UTF8String ?: "unknown error");
    return 0;
}

static NSMutableData *read_bytes(uc_engine *cpu,uint32_t address,size_t length)
{
    if (!length || length>128u*1024*1024 || !vita_guest_access(cpu,address,length,UC_PROT_READ)) return nil;
    NSMutableData *data=[NSMutableData dataWithLength:length];
    return data && uc_mem_read(cpu,address,data.mutableBytes,length)==UC_ERR_OK ? data : nil;
}

// Initialize every sample from the guest's existing resolved pixels before the game draws.
static int load_multisample_color(TVRenderer *r, id<MTLTexture> source, char *error, size_t n)
{
    NSArray *key = @[@"load color", @(source.pixelFormat), @(r->depth.pixelFormat), @(r->samples)];
    id<MTLRenderPipelineState> pipeline = [r->pipelines objectForKey:key];
    if (!pipeline) {
        NSError *reason = nil;
        if (!r->surfaceCopy) r->surfaceCopy = [r->device newLibraryWithSource:
            @"#include <metal_stdlib>\nusing namespace metal;\n"
             "vertex float4 surface_vertex(uint i [[vertex_id]]) {"
             "return float4(i==1?3.0:-1.0,i==2?3.0:-1.0,0.0,1.0); }\n"
             "fragment float4 surface_fragment(float4 p [[position]], texture2d<float, access::read> src [[texture(0)]]) {"
             "return src.read(uint2(p.xy)); }" options:nil error:&reason];
        if (!r->surfaceCopy) return failure(error,n,reason.localizedDescription);
        MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
        desc.vertexFunction = [r->surfaceCopy newFunctionWithName:@"surface_vertex"];
        desc.fragmentFunction = [r->surfaceCopy newFunctionWithName:@"surface_fragment"];
        desc.rasterSampleCount = r->samples;
        desc.colorAttachments[0].pixelFormat = source.pixelFormat;
        desc.depthAttachmentPixelFormat = desc.stencilAttachmentPixelFormat = r->depth.pixelFormat;
        pipeline = [r->device newRenderPipelineStateWithDescriptor:desc error:&reason];
        if (!pipeline) return failure(error,n,reason.localizedDescription);
        [r->pipelines setObject:pipeline forKey:key];
    }
    [r->encoder setRenderPipelineState:pipeline];
    [r->encoder setFragmentTexture:source atIndex:0];
    [r->encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    return 1;
}

int vita_metal_begin(struct vita_gxm_context *ctx,uc_engine *cpu,char *error,size_t n)
{
    @autoreleasepool {
        TVRenderer *r=(__bridge TVRenderer *)ctx->metal;
        if (!r) {
            r=[TVRenderer new]; r->device=MTLCreateSystemDefaultDevice(); r->queue=[r->device newCommandQueue];
            if (!r->queue) return failure(error,n,@"Metal device or queue unavailable");
            r->shaders=[NSCache new]; r->shaders.countLimit=160;
            r->pipelines=[NSCache new]; r->pipelines.countLimit=256;
            r->depthStates=[NSCache new]; r->depthStates.countLimit=96;
            const char *cacheSetting = getenv("TEXEL_VITA_TEXTURE_CACHE");
            const char *readbackSetting = getenv("TEXEL_VITA_GPU_READBACK");
            r->copyOnGPU = !readbackSetting || strcmp(readbackSetting, "cpu") != 0;
            if (!cacheSetting || strcmp(cacheSetting, "off") != 0) r->textureCache = [TVTextureCache new];
            ctx->metal=(__bridge_retained void *)r;
        }
        const struct vita_gxm_color *c=&ctx->color;
        MTLPixelFormat format;
        if (c->format==0) format=MTLPixelFormatRGBA8Unorm;
        else if (c->format==0x00100000) format=MTLPixelFormatBGRA8Unorm;
        else return failure(error,n,[NSString stringWithFormat:@"unsupported render target format %08x",c->format]);
        if (c->layout || c->flags&1 || !c->width || !c->height || c->pitch<c->width || c->pitch>8192 || c->height>4096)
            return failure(error,n,[NSString stringWithFormat:@"unsupported render target %ux%u, pitch %u, layout %u, flags 0x%x",
                                     c->width,c->height,c->pitch,c->layout,c->flags]);
        NSUInteger stride=(size_t)c->pitch*4, length=(c->height-1)*stride+c->width*4;
        const void *pixels = uc_embedder_ram_view(cpu, c->data, length, UC_PROT_READ | UC_PROT_WRITE);
        NSData * __attribute__((objc_precise_lifetime)) source = nil;
        if (!pixels) {
            source = read_bytes(cpu, c->data, length);
            if (!source || !vita_guest_access(cpu,c->data,length,UC_PROT_WRITE)) return failure(error,n,@"unmapped color surface");
            pixels = source.bytes;
        }
        MTLTextureDescriptor *desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:c->width height:c->height mipmapped:NO];
        desc.usage=MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        desc.storageMode=MTLStorageModeShared;
        r->color=[r->device newTextureWithDescriptor:desc];
        if (!r->color) return failure(error,n,@"color attachment allocation failed");
        r->samples = (c->flags & 2) && ctx->samples > 1 ? ctx->samples : 1;
        if (![r->device supportsTextureSampleCount:r->samples]) return failure(error,n,@"unsupported sample count");
        id<MTLTexture> initial = r->samples > 1 ? [r->device newTextureWithDescriptor:desc] : r->color;
        if (!initial) return failure(error,n,@"color load texture allocation failed");
        [initial replaceRegion:MTLRegionMake2D(0,0,c->width,c->height) mipmapLevel:0 withBytes:pixels bytesPerRow:stride];
        MTLRenderPassDescriptor *pass=[MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture=r->color;
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        if (r->samples > 1) {
            desc.textureType = MTLTextureType2DMultisample;
            desc.sampleCount = r->samples;
            desc.storageMode = MTLStorageModePrivate;
            desc.usage = MTLTextureUsageRenderTarget;
            id<MTLTexture> multisample = [r->device newTextureWithDescriptor:desc];
            if (!multisample) return failure(error,n,@"multisample attachment allocation failed");
            pass.colorAttachments[0].texture = multisample;
            pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            pass.colorAttachments[0].resolveTexture = r->color;
            pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
        }
        r->depth=nil;
        if (ctx->depth.depth || ctx->depth.stencil) {
            if (ctx->depth.control&6u) return failure(error,n,@"persistent depth/stencil surfaces are unsupported");
            desc.pixelFormat=MTLPixelFormatDepth32Float_Stencil8;
            desc.storageMode=MTLStorageModePrivate; desc.usage=MTLTextureUsageRenderTarget;
            r->depth=[r->device newTextureWithDescriptor:desc];
            if (!r->depth) return failure(error,n,@"depth and stencil attachment allocation failed");
            float background; memcpy(&background,&ctx->depth.clear_depth,4);
            pass.depthAttachment.texture=r->depth; pass.depthAttachment.loadAction=MTLLoadActionClear;
            pass.depthAttachment.storeAction=MTLStoreActionDontCare; pass.depthAttachment.clearDepth=isfinite(background)?background:1;
            pass.stencilAttachment.texture=r->depth; pass.stencilAttachment.loadAction=MTLLoadActionClear;
            pass.stencilAttachment.storeAction=MTLStoreActionDontCare; pass.stencilAttachment.clearStencil=ctx->depth.background&255;
        }
        r->commands=[r->queue commandBuffer];
        r->encoder=[r->commands renderCommandEncoderWithDescriptor:pass];
        if (!r->encoder) return failure(error,n,@"could not begin the render pass");
        return r->samples == 1 || load_multisample_color(r,initial,error,n);
    }
}

static TVShader *shader(TVRenderer *r,uc_engine *cpu,const struct vita_gxm_stage *stage,uint32_t format,int fragment,int invertY,char *error,size_t n)
{
    struct vita_patched_shader p;
    uint32_t header[3];
    if (uc_mem_read(cpu,stage->program,&p,sizeof(p))!=UC_ERR_OK || p.magic!=vita_program_magic ||
        p.fragment!=(unsigned)fragment || p.attribute_count>16 || p.stream_count>16 ||
        uc_mem_read(cpu,p.gxp,header,sizeof(header))!=UC_ERR_OK || header[0]!=0x00505847 || header[2]>4*1024*1024) {
        failure(error,n,@"invalid patched shader"); return nil;
    }
    NSMutableData *program=read_bytes(cpu,p.gxp,header[2]); if (!program) { failure(error,n,@"unmapped GXP program"); return nil; }
    uint32_t textureFormats[16]; for (int i=0;i<16;++i) textureFormats[i]=vita_texture_format(stage->textures[i]);
    NSMutableData *key=[program mutableCopy];
    [key appendBytes:&invertY length:sizeof(invertY)]; [key appendBytes:&format length:sizeof(format)]; [key appendBytes:textureFormats length:sizeof(textureFormats)];
    [key appendBytes:&p.attribute_count length:sizeof(p)-offsetof(struct vita_patched_shader,attribute_count)];
    TVShader *s=[r->shaders objectForKey:key]; if (s) return s;
    s=[TVShader new]; s->patch=p;
    if (!vita_compile_gxp(program.bytes,program.length,&p,format,invertY,textureFormats,&s->info,error,n)) return nil;
    NSError *err=nil;
    NSString *source=[NSString stringWithUTF8String:s->info.source]; free(s->info.source); s->info.source=NULL;
    id<MTLLibrary> library=[r->device newLibraryWithSource:source options:nil error:&err];
    s->function=[library newFunctionWithName:[NSString stringWithUTF8String:s->info.entry]];
    if (!s->function) { failure(error,n,err.localizedDescription ?: @"shader entry point unavailable"); return nil; }
    [r->shaders setObject:s forKey:key];
    return s;
}

// Attribute formats are consecutive by component count except for their scalar forms.
static MTLVertexFormat vertex_format(unsigned format,unsigned count)
{
    static const MTLVertexFormat formats[][4]={
        {MTLVertexFormatUChar,MTLVertexFormatUChar2,MTLVertexFormatUChar3,MTLVertexFormatUChar4},
        {MTLVertexFormatChar,MTLVertexFormatChar2,MTLVertexFormatChar3,MTLVertexFormatChar4},
        {MTLVertexFormatUShort,MTLVertexFormatUShort2,MTLVertexFormatUShort3,MTLVertexFormatUShort4},
        {MTLVertexFormatShort,MTLVertexFormatShort2,MTLVertexFormatShort3,MTLVertexFormatShort4},
        {MTLVertexFormatUCharNormalized,MTLVertexFormatUChar2Normalized,MTLVertexFormatUChar3Normalized,MTLVertexFormatUChar4Normalized},
        {MTLVertexFormatCharNormalized,MTLVertexFormatChar2Normalized,MTLVertexFormatChar3Normalized,MTLVertexFormatChar4Normalized},
        {MTLVertexFormatUShortNormalized,MTLVertexFormatUShort2Normalized,MTLVertexFormatUShort3Normalized,MTLVertexFormatUShort4Normalized},
        {MTLVertexFormatShortNormalized,MTLVertexFormatShort2Normalized,MTLVertexFormatShort3Normalized,MTLVertexFormatShort4Normalized},
        {MTLVertexFormatHalf,MTLVertexFormatHalf2,MTLVertexFormatHalf3,MTLVertexFormatHalf4},
        {MTLVertexFormatFloat,MTLVertexFormatFloat2,MTLVertexFormatFloat3,MTLVertexFormatFloat4},
    };
    return format<10 && count>0 && count<=4 ? formats[format][count-1] : MTLVertexFormatInvalid;
}

static int blend(MTLRenderPipelineColorAttachmentDescriptor *d,uint32_t b)
{
    static const MTLBlendOperation ops[]={MTLBlendOperationAdd,MTLBlendOperationAdd,MTLBlendOperationSubtract,
        MTLBlendOperationReverseSubtract,MTLBlendOperationMin,MTLBlendOperationMax};
    static const MTLBlendFactor factors[]={MTLBlendFactorZero,MTLBlendFactorOne,MTLBlendFactorSourceColor,
        MTLBlendFactorOneMinusSourceColor,MTLBlendFactorSourceAlpha,MTLBlendFactorOneMinusSourceAlpha,
        MTLBlendFactorDestinationColor,MTLBlendFactorOneMinusDestinationColor,MTLBlendFactorDestinationAlpha,
        MTLBlendFactorOneMinusDestinationAlpha,MTLBlendFactorSourceAlphaSaturated};
    d.writeMask=((b&1)?MTLColorWriteMaskAlpha:0)|((b&2)?MTLColorWriteMaskRed:0)|
                ((b&4)?MTLColorWriteMaskGreen:0)|((b&8)?MTLColorWriteMaskBlue:0);
    unsigned rc=(b>>8)&15,ac=(b>>12)&15,rs=(b>>16)&15,rd=(b>>20)&15,as=(b>>24)&15,ad=b>>28;
    if (rc>=6 || ac>=6 || rs>=11 || rd>=11 || as>=11 || ad>=11) return 0;
    d.blendingEnabled=rc||ac;
    d.rgbBlendOperation=ops[rc]; d.alphaBlendOperation=ops[ac];
    d.sourceRGBBlendFactor=rc?factors[rs]:MTLBlendFactorOne; d.destinationRGBBlendFactor=rc?factors[rd]:MTLBlendFactorZero;
    d.sourceAlphaBlendFactor=ac?factors[as]:MTLBlendFactorOne; d.destinationAlphaBlendFactor=ac?factors[ad]:MTLBlendFactorZero;
    return 1;
}

static id<MTLRenderPipelineState> pipeline(TVRenderer *r,TVShader *v,TVShader *f,char *error,size_t n)
{
    NSArray *key=@[v,f,@(r->color.pixelFormat),@(r->depth.pixelFormat),@(r->samples)];
    id<MTLRenderPipelineState> cached=[r->pipelines objectForKey:key]; if (cached) return cached;
    MTLRenderPipelineDescriptor *desc=[MTLRenderPipelineDescriptor new];
    desc.vertexFunction=v->function; desc.fragmentFunction=f->function;
    desc.colorAttachments[0].pixelFormat=r->color.pixelFormat;
    desc.rasterSampleCount=r->samples;
    if (r->depth) desc.depthAttachmentPixelFormat=desc.stencilAttachmentPixelFormat=r->depth.pixelFormat;
    if (!blend(desc.colorAttachments[0],f->patch.blend)) { failure(error,n,@"unsupported blend equation"); return nil; }
    MTLVertexDescriptor *layout=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0;i<v->patch.attribute_count;++i) {
        struct vita_vertex_attr a=v->patch.attributes[i]; unsigned loc=v->info.attribute_locations[i];
        if (loc>=31 || !(v->info.inputs & (1u<<loc))) continue;
        MTLVertexFormat fmt=vertex_format(a.format,a.components);
        if (!fmt || a.stream>=v->patch.stream_count || v->patch.streams[a.stream].source>1) {
            failure(error,n,@"unsupported vertex stream format"); return nil;
        }
        layout.attributes[loc].format=fmt; layout.attributes[loc].offset=a.offset; layout.attributes[loc].bufferIndex=a.stream;
        layout.layouts[a.stream].stride=v->patch.streams[a.stream].stride;
        layout.layouts[a.stream].stepFunction=MTLVertexStepFunctionPerVertex;
    }
    desc.vertexDescriptor=layout;
    NSError *err=nil;
    id<MTLRenderPipelineState> result=[r->device newRenderPipelineStateWithDescriptor:desc error:&err];
    if (!result) { failure(error,n,err.localizedDescription); return nil; }
    [r->pipelines setObject:result forKey:key]; return result;
}

static int bind_uniforms(TVRenderer *r,uc_engine *cpu,const struct vita_gxm_stage *stage,TVShader *s,bool fragment,
                         const float *render,size_t renderSize,char *error,size_t n)
{
    if (s->info.render_info>=0) {
        if (fragment) [r->encoder setFragmentBytes:render length:renderSize atIndex:s->info.render_info];
        else [r->encoder setVertexBytes:render length:renderSize atIndex:s->info.render_info];
    }
    if (s->info.uniform_data<0) return 1;
    size_t bytes=0; for (unsigned i=0;i<15;++i) bytes+=(s->info.uniform_bytes[i]+15)&~15u;
    id<MTLBuffer> buf=[r->device newBufferWithLength:MAX(bytes,16) options:MTLResourceStorageModeShared];
    if (!buf) return failure(error,n,@"uniform allocation failed");
    size_t offset=0;
    for (unsigned i=0;i<15;++i) {
        size_t size=s->info.uniform_bytes[i];
        if (size && stage->uniforms[i] && uc_mem_read(cpu,stage->uniforms[i],(uint8_t *)buf.contents+offset,size)!=UC_ERR_OK)
            return failure(error,n,@"unmapped uniform data");
        offset+=(size+15)&~15ul;
    }
    if (fragment) [r->encoder setFragmentBuffer:buf offset:0 atIndex:s->info.uniform_data];
    else [r->encoder setVertexBuffer:buf offset:0 atIndex:s->info.uniform_data];
    return 1;
}

static id<MTLDepthStencilState> depth_state(TVRenderer *r,const struct vita_gxm_context *c)
{
    uint32_t words[8]={c->depth_func,c->depth_write}; memcpy(words+2,c->stencil,sizeof(c->stencil));
    NSData *key=[NSData dataWithBytes:words length:sizeof(words)];
    id<MTLDepthStencilState> state=[r->depthStates objectForKey:key]; if (state) return state;
    MTLDepthStencilDescriptor *desc=[MTLDepthStencilDescriptor new];
    desc.depthCompareFunction=(MTLCompareFunction)((c->depth_func>>22)&7);
    desc.depthWriteEnabled=!c->depth_write;
    MTLStencilDescriptor *stencil=[MTLStencilDescriptor new];
    const MTLStencilOperation op[]={MTLStencilOperationKeep,MTLStencilOperationZero,MTLStencilOperationReplace,
        MTLStencilOperationIncrementClamp,MTLStencilOperationDecrementClamp,MTLStencilOperationInvert,
        MTLStencilOperationIncrementWrap,MTLStencilOperationDecrementWrap};
    stencil.stencilCompareFunction=(MTLCompareFunction)((c->stencil[0]>>25)&7);
    stencil.stencilFailureOperation=op[c->stencil[1]&7]; stencil.depthFailureOperation=op[c->stencil[2]&7];
    stencil.depthStencilPassOperation=op[c->stencil[3]&7]; stencil.readMask=c->stencil[4]&255; stencil.writeMask=c->stencil[5]&255;
    desc.frontFaceStencil=stencil; desc.backFaceStencil=stencil;
    state=[r->device newDepthStencilStateWithDescriptor:desc];
    if (state) [r->depthStates setObject:state forKey:key]; return state;
}

static int set_streams(TVRenderer *r,uc_engine *cpu,const struct vita_gxm_context *ctx,TVShader *v,uint32_t maxIndex,char *error,size_t n)
{
    unsigned ends[16]={0};
    const unsigned sizes[]={1,1,2,2,1,1,2,2,2,4};
    for (unsigned i=0;i<v->patch.attribute_count;++i) {
        struct vita_vertex_attr a=v->patch.attributes[i]; unsigned loc=v->info.attribute_locations[i];
        if (loc>=31 || !(v->info.inputs & (1u<<loc))) continue;
        if (a.stream>=16 || a.format>=10) return failure(error,n,@"invalid vertex data");
        ends[a.stream]=MAX(ends[a.stream], a.offset+sizes[a.format]*a.components);
    }
    for (unsigned i=0;i<v->patch.stream_count;++i) {
        if (!ends[i]) continue;
        uint64_t bytes=(uint64_t)maxIndex*v->patch.streams[i].stride+ends[i];
        NSData *vertices=read_bytes(cpu,ctx->streams[i],bytes);
        if (!vertices) return failure(error,n,@"unmapped vertex stream");
        id<MTLBuffer> b=[r->device newBufferWithBytes:vertices.bytes length:vertices.length options:MTLResourceStorageModeShared];
        if (!b) return failure(error,n,@"vertex buffer allocation failed");
        [r->encoder setVertexBuffer:b offset:0 atIndex:i];
    }
    return 1;
}

static int bind_textures(TVRenderer *r,uc_engine *cpu,const struct vita_gxm_stage *stage,TVShader *s,bool fragment,char *error,size_t n)
{
    for (unsigned i=0;i<16;++i) {
        if (!(s->info.textures & (1u<<i))) continue;
        const uint32_t *w=stage->textures[i];
        id<MTLTexture> texture=vita_metal_texture(r->device,cpu,w,r->textureCache);
        id<MTLSamplerState> sampler=vita_metal_sampler(r->device,w,r->textureCache);
        if (!texture || !sampler) return failure(error,n,[NSString stringWithFormat:@"unsupported or unmapped texture %u (%08x)",i,vita_texture_format(w)]);
        if (fragment) {
            [r->encoder setFragmentTexture:texture atIndex:i]; [r->encoder setFragmentSamplerState:sampler atIndex:i];
        } else {
            [r->encoder setVertexTexture:texture atIndex:i]; [r->encoder setVertexSamplerState:sampler atIndex:i];
        }
    }
    return 1;
}

int vita_metal_draw(struct vita_gxm_context *c,uc_engine *cpu,uint32_t primitive,uint32_t indexType,uint32_t address,
                    uint32_t count,char *error,size_t n)
{
    @autoreleasepool {
        TVRenderer *r=(__bridge TVRenderer *)c->metal;
        if (!r || !r->encoder) return failure(error,n,@"draw outside a render pass");
        if (!count) return 1;
        if (count>1024*1024 || (indexType!=0 && indexType!=0x01000000)) return failure(error,n,@"unsupported index buffer");
        NSUInteger bytesPerIndex=indexType?4:2;
        NSData *indices=read_bytes(cpu,address,(size_t)count*bytesPerIndex);
        if (!indices) return failure(error,n,@"unmapped index buffer");
        const uint32_t *large=indices.bytes; const uint16_t *small=indices.bytes;
        uint32_t maxIndex=0;
        for (unsigned i=0;i<count;++i) maxIndex=MAX(maxIndex,indexType?large[i]:small[i]);
        MTLPrimitiveType type;
        switch (primitive) {
        case 0: type=MTLPrimitiveTypeTriangle; break;
        case 0x04000000: type=MTLPrimitiveTypeLine; break;
        case 0x08000000: type=MTLPrimitiveTypePoint; break;
        case 0x0c000000: type=MTLPrimitiveTypeTriangleStrip; break;
        case 0x10000000: {
            if (count<3) return 1;
            NSMutableData *triangles=[NSMutableData dataWithLength:(size_t)(count-2)*3*4];
            uint32_t *out=triangles.mutableBytes;
            for (unsigned i=1;i<count-1;++i) {
                *out++=indexType?large[0]:small[0]; *out++=indexType?large[i]:small[i]; *out++=indexType?large[i+1]:small[i+1];
            }
            indices=triangles; count=(count-2)*3; indexType=0x01000000; type=MTLPrimitiveTypeTriangle; break;
        }
        default: return failure(error,n,@"unsupported draw primitive");
        }
        bool real=c->viewport_set && !c->viewport_disabled;
        if (real && c->viewport[1]<0) return failure(error,n,@"negative viewport width");
        TVShader *v=shader(r,cpu,&c->stages[0],c->color.format,0,!real || c->viewport[3]>=0,error,n);
        TVShader *f=shader(r,cpu,&c->stages[1],c->color.format,1,0,error,n);
        if (!v || !f) return 0;
        id<MTLRenderPipelineState> pipe=pipeline(r,v,f,error,n); if (!pipe) return 0;
        if (!set_streams(r,cpu,c,v,maxIndex,error,n)) return 0;
        [r->encoder setRenderPipelineState:pipe];
        [r->encoder setFrontFacingWinding:MTLWindingCounterClockwise];
        [r->encoder setCullMode:c->cull==1?MTLCullModeBack:c->cull==2?MTLCullModeFront:MTLCullModeNone];
        if (c->polygon && c->polygon!=0x28000) return failure(error,n,@"unsupported polygon mode");
        [r->encoder setTriangleFillMode:c->polygon?MTLTriangleFillModeLines:MTLTriangleFillModeFill];
        if (r->depth) {
            [r->encoder setDepthStencilState:depth_state(r,c)]; [r->encoder setStencilReferenceValue:c->stencil_ref];
        }
        MTLViewport viewport={0,0,c->color.width,c->color.height,0,1};
        if (real) {
            viewport.originX=c->viewport[0]-fabsf(c->viewport[1]); viewport.width=2*fabsf(c->viewport[1]);
            viewport.originY=c->viewport[2]-fabsf(c->viewport[3]); viewport.height=2*fabsf(c->viewport[3]);
            if (viewport.width==0 || viewport.height==0) return 1;
        }
        [r->encoder setViewport:viewport];
        MTLScissorRect clip={0,0,MIN(c->region[0]+1,c->color.width),MIN(c->region[1]+1,c->color.height)};
        if (c->clip_mode==0x40000000) return 1;
        if (c->clip_mode==0xc0000000) return failure(error,n,@"inverse region clipping is unsupported");
        if (c->clip_mode==0x80000000) {
            unsigned right=MIN(c->clip[2]+1,clip.width),bottom=MIN(c->clip[3]+1,clip.height);
            if (c->clip[0]>=right || c->clip[1]>=bottom) return 1;
            clip=(MTLScissorRect){c->clip[0],c->clip[1],right-c->clip[0],bottom-c->clip[1]};
        }
        [r->encoder setScissorRect:clip];
        // These fields match the pinned shader translator with memory mapping and texture viewports disabled.
        float vi[12]={1,1,1,1,real,c->color.width,c->color.height,real?c->viewport[4]:0,real?c->viewport[5]:1};
        float fi[8]={0,0,0,0,1};
        if (!bind_uniforms(r,cpu,&c->stages[0],v,false,vi,sizeof(vi),error,n) ||
            !bind_uniforms(r,cpu,&c->stages[1],f,true,fi,sizeof(fi),error,n) ||
            !bind_textures(r,cpu,&c->stages[0],v,false,error,n) ||
            !bind_textures(r,cpu,&c->stages[1],f,true,error,n)) return 0;
        id<MTLBuffer> ib=[r->device newBufferWithBytes:indices.bytes length:indices.length options:MTLResourceStorageModeShared];
        if (!ib) return failure(error,n,@"index allocation failed");
        [r->encoder drawIndexedPrimitives:type indexCount:count indexType:indexType?MTLIndexTypeUInt32:MTLIndexTypeUInt16 indexBuffer:ib indexBufferOffset:0];
        return 1;
    }
}

int vita_metal_end(struct vita_gxm_context *c,uc_engine *cpu,char *error,size_t n)
{
    @autoreleasepool {
        TVRenderer *r=(__bridge TVRenderer *)c->metal;
        if (!r || !r->encoder) return failure(error,n,@"missing render pass");
        [r->encoder endEncoding];
        r->encoder = nil;
        size_t row = (size_t)c->color.width * 4, height = c->color.height;
        size_t gpuStride = (row + 255) & ~(size_t)255;
        size_t guestStride = (size_t)c->color.pitch * 4;
        size_t extent = (height - 1) * guestStride + row;
        id<MTLBlitCommandEncoder> blit = nil;
        if (r->copyOnGPU) {
            if (r->readback.length < gpuStride * height)
                r->readback = [r->device newBufferWithLength:gpuStride * height options:MTLResourceStorageModeShared];
            if (r->readback) blit = [r->commands blitCommandEncoder];
        }
        if (blit) {
            [blit copyFromTexture:r->color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(c->color.width, height, 1) toBuffer:r->readback destinationOffset:0
           destinationBytesPerRow:gpuStride destinationBytesPerImage:gpuStride * height];
            [blit endEncoding];
        }
        [r->commands commit];
        [r->commands waitUntilCompleted];
        if (r->commands.status!=MTLCommandBufferStatusCompleted) return failure(error,n,r->commands.error.localizedDescription ?: @"GPU submission failed");
        uint8_t *guest = uc_embedder_ram_view(cpu, c->color.data, extent, UC_PROT_WRITE);
        NSMutableData * __attribute__((objc_precise_lifetime)) copy = nil;
        const uint8_t *source = r->readback.contents;
        if (!blit) {
            if (!guest) copy = [NSMutableData dataWithLength:row * height];
            if (!guest && !copy) return failure(error, n, @"could not allocate color readback");
            [r->color getBytes:guest ? guest : copy.mutableBytes bytesPerRow:guest ? guestStride : row
                    fromRegion:MTLRegionMake2D(0, 0, c->color.width, height) mipmapLevel:0];
            source = copy.bytes;
            gpuStride = row;
        }
        if (guest && blit) {
            if (row == gpuStride && row == guestStride) memcpy(guest, source, extent);
            else for (size_t y = 0; y < height; ++y) memcpy(guest + y * guestStride, source + y * gpuStride, row);
        } else if (!guest && row == gpuStride && row == guestStride) {
            if (uc_mem_write(cpu, c->color.data, source, extent) != UC_ERR_OK) return failure(error,n,@"could not store color surface");
        } else if (!guest) {
            for (size_t y = 0; y < height; ++y)
                if (uc_mem_write(cpu, (uint64_t)c->color.data + y * guestStride, source + y * gpuStride, row) != UC_ERR_OK)
                    return failure(error,n,@"could not store color surface");
        }
        r->color=nil; r->depth=nil; r->commands=nil;
        return 1;
    }
}

void vita_metal_close(void *handle)
{
    if (!handle) return;
    @autoreleasepool {
        TVRenderer *r=(__bridge_transfer TVRenderer *)handle;
        if (r->encoder) [r->encoder endEncoding];
    }
}
