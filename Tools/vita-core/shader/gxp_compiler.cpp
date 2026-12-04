// SPDX-License-Identifier: GPL-3.0-or-later
#include "gxp_compiler.h"
#include <shader/spirv_recompiler.h>
#include <shader/usse_program_analyzer.h>
#include <spirv_msl.hpp>
#include <algorithm>
#include <cstdio>
#include <cstring>

namespace {
bool span(size_t length, size_t field, uint32_t offset, uint32_t count, size_t stride) {
    if (!count) return true;
    size_t start = field + static_cast<size_t>(offset);
    return offset && start <= length && count <= (length - start) / stride;
}

bool valid_program(const SceGxmProgram &p, size_t size) {
    if (p.magic != 0x00505847 || p.major_version != 1 || p.size != size || size > 4*1024*1024 ||
        p.parameter_count > 4096 || p.primary_program_instr_count > 65536 || p.secondary_program_instr_count > 65536 ||
        p.default_uniform_buffer_count > 16384) return false;
#define GXP_SPAN(field,count,type) span(size,offsetof(SceGxmProgram,field),p.field,count,sizeof(type))
    if (!GXP_SPAN(parameters_offset,p.parameter_count,SceGxmProgramParameter) ||
        !GXP_SPAN(primary_program_offset,p.primary_program_instr_count,uint64_t) ||
        !GXP_SPAN(secondary_program_offset,p.secondary_program_instr_count,uint64_t) ||
        !GXP_SPAN(varyings_offset,1,SceGxmProgramVertexVaryings) ||
        !GXP_SPAN(literals_offset,p.literals_count,SceGxmProgramLiteral) ||
        !GXP_SPAN(uniform_buffer_offset,p.uniform_buffer_count,SceGxmUniformBufferInfo) ||
        !GXP_SPAN(dependent_sampler_offset,p.dependent_sampler_count,SceGxmDependentSampler) ||
        !GXP_SPAN(texture_buffer_dependent_sampler_offset,p.texture_buffer_dependent_sampler_count,SceGxmDependentSampler) ||
        !GXP_SPAN(container_offset,p.container_count,SceGxmProgramParameterContainer)) return false;
#undef GXP_SPAN
    const auto *base=reinterpret_cast<const uint8_t *>(&p);
    const auto *table=p.program_parameters();
    for (uint32_t i=0;i<p.parameter_count;++i) {
        const auto &q=table[i];
        int64_t start=(reinterpret_cast<const uint8_t *>(&q)-base)+static_cast<int64_t>(q.name_offset);
        if (!q.name_offset || start<0 || static_cast<uint64_t>(start)>=size || !memchr(base+start,0,size-start)) return false;
        if (q.category == SCE_GXM_PARAMETER_CATEGORY_ATTRIBUTE && q.resource_index>=64) return false;
        if (q.category == SCE_GXM_PARAMETER_CATEGORY_SAMPLER && q.resource_index>=16) return false;
    }
    const auto *vary=p.vertex_varyings();
    if (p.is_fragment() && !span(size,reinterpret_cast<const uint8_t *>(&vary->vertex_outputs1)-base,
                                vary->vertex_outputs1,vary->varyings_count,sizeof(SceGxmProgramAttributeDescriptor))) return false;
    return true;
}
}

extern "C" int vita_compile_gxp(const void *bytes, size_t length, const vita_patched_shader *program,
                                 uint32_t color, int invert_y, const uint32_t formats[16], vita_msl_shader *out,
                                 char *error, size_t error_size) {
    *out={}; out->render_info=-1; out->uniform_data=-1;
    if (!bytes || length<sizeof(SceGxmProgram) || !program || program->attribute_count>16) {
        snprintf(error,error_size,"Invalid Vita shader header."); return 0;
    }
    const auto &p=*static_cast<const SceGxmProgram *>(bytes);
    if (!valid_program(p,length) || static_cast<uint32_t>(p.is_fragment())!=program->fragment) {
        snprintf(error,error_size,"The Vita shader contains an invalid program table."); return 0;
    }
    try {
        std::vector<SceGxmVertexAttribute> attrs(program->attribute_count);
        static_assert(sizeof(SceGxmVertexAttribute)==sizeof(vita_vertex_attr));
        if (!attrs.empty()) memcpy(attrs.data(),program->attributes,attrs.size()*sizeof(attrs[0]));
        shader::Hints hints{}; hints.attributes=&attrs; hints.color_format=static_cast<SceGxmColorFormat>(color);
        for (unsigned i=0;i<16;++i) {
            auto fmt=formats ? static_cast<SceGxmTextureFormat>(formats[i]) : SCE_GXM_TEXTURE_FORMAT_U8U8U8U8_ABGR;
            hints.vertex_textures[i]=hints.fragment_textures[i]=fmt;
        }
        FeatureState features{}; features.spirv_shader=true;
        UniformBufferSizes sizes{};
        shader::usse::get_uniform_buffer_sizes(p,sizes);
        for (size_t i=0;i<sizes.size();++i) {
            if (sizes[i]>65536) { snprintf(error,error_size,"Invalid Vita uniform buffer size."); return 0; }
            out->uniform_bytes[i]=sizes[i]*4;
        }
        if (!p.is_fragment()) {
            shader::usse::AttributeInformationMap info;
            shader::usse::get_attribute_informations(p,info);
            for (size_t i=0;i<attrs.size();++i) {
                const auto it=info.find(attrs[i].regIndex);
                out->attribute_locations[i]=info.empty() ? i : (it==info.end() || it->second.location>=31 ? 255 : it->second.location);
            }
        }
        auto translated=shader::convert_gxp(p,std::to_string(p.binary_guid),features,shader::Target::SpirVVulkan,hints);
        if (translated.spirv.empty()) { snprintf(error,error_size,"The Vita shader translator returned no instructions."); return 0; }
        spirv_cross::CompilerMSL msl(std::move(translated.spirv));
        auto common=msl.get_common_options();
        common.vertex.flip_vert_y=!p.is_fragment() && invert_y;
        msl.set_common_options(common);
        auto options=msl.get_msl_options();
        options.platform=spirv_cross::CompilerMSL::Options::iOS; options.set_msl_version(2,3);
        msl.set_msl_options(options);
        auto stage=p.is_fragment() ? spv::ExecutionModelFragment : spv::ExecutionModelVertex;
        auto resources=msl.get_shader_resources();
        // Keep Metal vertex streams in slots 0-15. The renderer owns slots 16 and 17.
        for (const auto &r: resources.uniform_buffers) {
            spirv_cross::MSLResourceBinding b{}; b.stage=stage;
            b.desc_set=msl.get_decoration(r.id,spv::DecorationDescriptorSet);
            b.binding=msl.get_decoration(r.id,spv::DecorationBinding); b.msl_buffer=16;
            msl.add_msl_resource_binding(b); out->render_info=16;
        }
        for (const auto &r: resources.storage_buffers) {
            spirv_cross::MSLResourceBinding b{}; b.stage=stage;
            b.desc_set=msl.get_decoration(r.id,spv::DecorationDescriptorSet);
            b.binding=msl.get_decoration(r.id,spv::DecorationBinding); b.msl_buffer=17;
            msl.add_msl_resource_binding(b); out->uniform_data=17;
        }
        for (const auto &r: resources.sampled_images) {
            spirv_cross::MSLResourceBinding b{}; b.stage=stage;
            b.desc_set=msl.get_decoration(r.id,spv::DecorationDescriptorSet);
            b.binding=msl.get_decoration(r.id,spv::DecorationBinding);
            if (b.binding>=16) { snprintf(error,error_size,"Invalid Vita texture unit."); return 0; }
            b.msl_texture=b.msl_sampler=b.binding; msl.add_msl_resource_binding(b);
            out->textures|=1u<<b.binding;
        }
        for (const auto &r: resources.stage_inputs) {
            uint32_t location=msl.get_decoration(r.id,spv::DecorationLocation);
            if (location<32) out->inputs|=1u<<location;
        }
        const std::string name=stage==spv::ExecutionModelVertex ? "vita_vertex" : "vita_fragment";
        auto entries=msl.get_entry_points_and_stages();
        if(entries.size()!=1) { snprintf(error,error_size,"Unexpected Vita shader entry points."); return 0; }
        msl.rename_entry_point(entries[0].name,name,stage);
        auto source=msl.compile();
        snprintf(out->entry,sizeof(out->entry),"%s",name.c_str());
        out->source=strdup(source.c_str());
        if (!out->source) { snprintf(error,error_size,"Could not allocate Metal shader source."); return 0; }
        return 1;
    } catch (const std::exception &e) {
        snprintf(error,error_size,"Could not translate Vita shader: %.140s",e.what()); return 0;
    }
}
