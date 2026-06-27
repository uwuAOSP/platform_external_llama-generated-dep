#!/usr/bin/env bash
#
# Copyright (C) 2026 The uwuAOSP Project
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Regenerate Vulkan shader sources consumed by external/llama/Android.bp.
#
# Requirements:
#   - cmake
#   - a host C++ compiler
#   - glslc, provided by Vulkan SDK / shaderc package
#

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
top="$(cd "${script_dir}/../.." && pwd)"

llama_dir="${LLAMA_DIR:-${top}/external/llama}"
out_dir="${OUT_DIR:-${script_dir}/generated}"
build_dir="${BUILD_DIR:-/tmp/llama-vulkan-shaders-gen-build}"
spv_dir="${SPV_DIR:-/tmp/llama-vulkan-shaders-spv}"
glslc="${GLSLC:-$(command -v glslc || true)}"

if [[ -z "${glslc}" || ! -x "${glslc}" ]]; then
    echo "error: glslc not found; set GLSLC=/path/to/glslc" >&2
    exit 1
fi

shader_dir="${llama_dir}/ggml/src/ggml-vulkan/vulkan-shaders"
generator_src="${shader_dir}/vulkan-shaders-gen.cpp"

if [[ ! -f "${generator_src}" ]]; then
    echo "error: missing ${generator_src}" >&2
    exit 1
fi

mkdir -p "${out_dir}" "${spv_dir}"
rm -rf "${spv_dir:?}"/*
find "${out_dir}" -maxdepth 1 -type f ! -name ".gitkeep" -delete

cmake -S "${shader_dir}" -B "${build_dir}" \
    -DCMAKE_BUILD_TYPE=Release \
    -DGGML_VULKAN_COOPMAT_GLSLC_SUPPORT=ON \
    -DGGML_VULKAN_COOPMAT2_GLSLC_SUPPORT=ON \
    -DGGML_VULKAN_INTEGER_DOT_GLSLC_SUPPORT=ON \
    -DGGML_VULKAN_BFLOAT16_GLSLC_SUPPORT=ON
cmake --build "${build_dir}" --config Release

generator="${build_dir}/vulkan-shaders-gen"
if [[ ! -x "${generator}" && -x "${build_dir}/Release/vulkan-shaders-gen" ]]; then
    generator="${build_dir}/Release/vulkan-shaders-gen"
fi
if [[ ! -x "${generator}" ]]; then
    echo "error: vulkan-shaders-gen was not built" >&2
    exit 1
fi

header="${out_dir}/ggml-vulkan-shaders.hpp"
"${generator}" \
    --output-dir "${spv_dir}" \
    --target-hpp "${header}"

for shader in "${shader_dir}"/*.comp; do
    base="$(basename "${shader}")"
    "${generator}" \
        --glslc "${glslc}" \
        --source "${shader}" \
        --output-dir "${spv_dir}" \
        --target-hpp "${header}" \
        --target-cpp "${out_dir}/${base}.cpp"
done

find "${out_dir}" -maxdepth 1 -name "*.cpp.d" -delete

# Keep the largest generated shader split into two translation units. This avoids
# very large single-object compiles in Soong while preserving the same symbols.
mul_mm="${out_dir}/mul_mm.comp.cpp"
if [[ -f "${mul_mm}" ]]; then
    split_line="$(grep -n -m1 '^const uint64_t matmul_id_subgroup_q6_k_f32_f16acc_len' "${mul_mm}" | cut -d: -f1 || true)"
    if [[ -z "${split_line}" || "${split_line}" -le 3 ]]; then
        echo "error: unable to find mul_mm split point" >&2
        exit 1
    fi

    head -n "$((split_line - 1))" "${mul_mm}" > "${out_dir}/mul_mm_part00.comp.cpp"
    {
        sed -n '1,2p' "${mul_mm}"
        sed -n "${split_line},\$p" "${mul_mm}"
    } > "${out_dir}/mul_mm_part01.comp.cpp"
    rm -f "${mul_mm}"
fi

cpp_count="$(find "${out_dir}" -maxdepth 1 -name "*.cpp" | wc -l)"
echo "Generated ${cpp_count} Vulkan shader source files in ${out_dir}"

llama_commit="$(git -C "${llama_dir}" rev-parse HEAD)"
commit_message="llama-generated-dep: Generate from snapshot of ${llama_commit}"

if [[ -t 0 ]]; then
    printf "Commit external/llama-generated-dep changes now? [y/N] "
    read -r answer
    case "${answer}" in
        y|Y|yes|YES)
            if ! repo_top="$(git -C "${script_dir}" rev-parse --show-toplevel 2>/dev/null)"; then
                echo "error: ${script_dir} is not inside a git repository" >&2
                exit 1
            fi
            git -C "${repo_top}" add -A "${script_dir}"
            git -C "${repo_top}" commit -sm "${commit_message}"
            ;;
        *)
            echo "Skipped commit: ${commit_message}"
            ;;
    esac
else
    echo "Skipped commit prompt in non-interactive mode: ${commit_message}"
fi
