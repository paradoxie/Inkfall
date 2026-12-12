#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

root="$(cd "$(dirname "$0")/.." && pwd)"
native_build="$(mktemp -d -t qwen-dictation)"
trap 'rm -rf "$native_build"' EXIT
model=
if [[ ${1:-} == --test-model && $# == 2 ]]; then
    model="$(cd "$2" && pwd)"
    app="$native_build/Probe.app"
elif [[ $# == 1 && $1 != --test-model ]]; then
    app="$1"
else
    echo "Usage: $0 APP_PATH | --test-model MODEL_DIR" >&2
    exit 2
fi
rev=924694251d9e0f18e5d86bbd06aa3ab5f870002d
base="https://raw.githubusercontent.com/antirez/qwen-asr/$rev"
cache="$root/.build/qwen-native/$rev"
mkdir -p "$cache" "$app/Contents/Frameworks" "$app/Contents/Resources/Licenses"
cd "$cache"
sources=(qwen_asr.c qwen_asr_{audio,decoder,encoder,kernels,kernels_avx,kernels_generic,kernels_neon,safetensors,tokenizer}.c)
headers=(qwen_asr.h qwen_asr_{audio,cuda,kernels,kernels_impl,rocm,safetensors,tokenizer}.h)
expected=bde3edd52ebe7b1a909f7351d300e66f596145d641291745aee36b054c572b3a
source_digest() { cat LICENSE "${sources[@]}" "${headers[@]}" | shasum -a 256 | cut -d ' ' -f 1; }
if [[ "$(source_digest 2>/dev/null || true)" != "$expected" ]]; then
    printf '%s\n' LICENSE "${sources[@]}" "${headers[@]}" | xargs -P 4 -n 1 /bin/bash -ec '
        file="$2"
        temp="$(mktemp "./$file.XXXXXX")"
        curl -qfsSL --proto "=https" --retry 2 --max-time 90 "$1/$file" -o "$temp"
        mv "$temp" "$file"
    ' fetch "$base"
fi
[[ "$(source_digest)" == "$expected" ]] || { echo "Qwen 运行库源码校验失败" >&2; exit 1; }
license_sha=a44a6081c73ad75f0255bb2bb5cab74ef1829565a895a24e53a4f11290ab7655
if ! echo "$license_sha  model-LICENSE" | shasum -a 256 -c --status 2>/dev/null; then
    license_temp="$(mktemp ./model-LICENSE.XXXXXX)"
    curl -qfsSL --proto '=https' --retry 2 --max-time 90 \
        https://raw.githubusercontent.com/QwenLM/Qwen3-ASR/7c6daf77a2421100f5fb066495372c00129d39ff/LICENSE -o "$license_temp"
    echo "$license_sha  $license_temp" | shasum -a 256 -c --status
    mv "$license_temp" model-LICENSE
fi
cp "${sources[@]}" "${headers[@]}" "$native_build/"
cd "$native_build"
patch -s -F 0 -p1 < "$root/Native/qwen-asr.patch"
xcrun clang -target arm64-apple-macosx14.0 -mcpu=apple-m1 -O3 -ffast-math -DUSE_BLAS -DACCELERATE_NEW_LAPACK -I"$root/Native" \
    -dynamiclib -install_name @rpath/libQwenASR.dylib -framework Accelerate "${sources[@]}" "$root/Native/DictationGPU.c" \
    -o "$app/Contents/Frameworks/libQwenASR.dylib"
mlx="$root/.build/qwen-native/mlx-0.25.2"
mkdir -p "$mlx"
wheel="$mlx/mac14-arm64.whl"
digest=c965289d64814005f85c4b121d5df00889a0ea5160883a62edb396b360bf5736
if ! echo "$digest  $wheel" | shasum -a 256 -c --status 2>/dev/null; then
    curl -qfsSL --proto '=https' --retry 2 --max-time 600 'https://files.pythonhosted.org/packages/a9/ab/cb2749c8cc5044501d0ef467bf787505652abbe2d54897915cc207c2425b/mlx-0.25.2-cp312-cp312-macosx_14_0_arm64.whl' -o "$native_build/mlx.whl"
    echo "$digest  $native_build/mlx.whl" | shasum -a 256 -c --status
    mv "$native_build/mlx.whl" "$wheel"
fi
unzip -q "$wheel" 'mlx/include/*' 'mlx/lib/libmlx.dylib' 'mlx-0.25.2.dist-info/licenses/LICENSE' -d "$native_build/sdk"
sdk="$native_build/sdk/mlx"
framework="$app/Contents/Frameworks/MLX.framework"
version="$framework/Versions/A"
mkdir -p "$version/Resources"
cp "$sdk/lib/libmlx.dylib" "$version/MLX"
# 发布包使用已经编译好的 GPU 程序，首次听写无需安装工具链或重新编译。
gzip -dc "$root/Native/DictationKernels.metallib.gz" > "$version/Resources/mlx.metallib"
echo "03e6fbe49e1ee207ede4aa518ccb2e9da6c3f29ff2f15b1b3b9021974bf119aa  $version/Resources/mlx.metallib" | shasum -a 256 -c --status
ln -sfn A "$framework/Versions/Current"
ln -sfn Versions/Current/MLX "$framework/MLX"
ln -sfn Versions/Current/Resources "$framework/Resources"
metadata="$version/Resources/Info.plist"
plutil -create xml1 "$metadata"
plutil -insert CFBundleIdentifier -string com.paradoxie.inkfall.mlx "$metadata"
plutil -insert CFBundleExecutable -string MLX "$metadata"
plutil -insert CFBundlePackageType -string FMWK "$metadata"
plutil -insert CFBundleVersion -string 0.25.2 "$metadata"
plutil -insert CFBundleShortVersionString -string 0.25.2 "$metadata"
install_name_tool -id @rpath/MLX.framework/Versions/A/MLX "$version/MLX"
xcrun strip -x "$version/MLX"
codesign --force --sign - "$framework"
cp "$native_build/sdk/mlx-0.25.2.dist-info/licenses/LICENSE" "$app/Contents/Resources/Licenses/MLX-MIT.txt"
xcrun clang++ -std=c++17 -O3 -target arm64-apple-macosx14.0 -I"$sdk/include" "$root/Native/DictationGPU.cpp" \
    -F"$app/Contents/Frameworks" -framework MLX -Wl,-rpath,@loader_path -dynamiclib -install_name @rpath/libDictationGPU.dylib \
    -o "$app/Contents/Frameworks/libDictationGPU.dylib"
cp "$cache/LICENSE" "$app/Contents/Resources/Licenses/qwen-asr-MIT.txt"
cp "$cache/model-LICENSE" "$app/Contents/Resources/Licenses/Qwen3-ASR-Apache-2.0.txt"

if [[ -n "$model" ]]; then
    frameworks="$app/Contents/Frameworks"
    xcrun clang -O2 "$root/Tests/Native/QwenMemoryTests.c" -o memory-tests
    ./memory-tests "$frameworks/libQwenASR.dylib"
    xcrun clang -O2 -I. -I"$root/Native" "$root/Tests/Native/QwenStreamingTests.c" \
        -L"$frameworks" -lQwenASR -Wl,-rpath,"$frameworks" -o streaming-tests
    /usr/bin/say -v Tingting -o phrase.aiff '我们明天下午三点开会，请带上今天的会议纪要。'
    /usr/bin/afconvert -f WAVE -d LEI16@16000 -c 1 phrase.aiff phrase.wav
    ./streaming-tests "$model" phrase.wav < phrase.wav
fi
