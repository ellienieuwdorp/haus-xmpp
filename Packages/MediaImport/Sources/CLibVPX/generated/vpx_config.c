/* Copyright (c) 2011 The WebM project authors. All Rights Reserved. */
/*  */
/* Use of this source code is governed by a BSD-style license */
/* that can be found in the LICENSE file in the root of the source */
/* tree. An additional intellectual property rights grant can be found */
/* in the file PATENTS.  All contributing project authors may */
/* be found in the AUTHORS file in the root of the source tree. */
#include "vpx/vpx_codec.h"
static const char* const cfg = "--target=arm64-darwin25-gcc --disable-examples --disable-tools --disable-docs --disable-unit-tests --disable-vp8-encoder --disable-vp9-encoder --enable-vp8-decoder --enable-vp9-decoder --enable-vp9-highbitdepth --disable-neon-dotprod --disable-neon-i8mm --disable-sve --disable-sve2 --disable-runtime-cpu-detect --enable-multithread --disable-webm-io --disable-libyuv --size-limit=4096x4096 --disable-install-docs --disable-install-bins";
const char *vpx_codec_build_config(void) {return cfg;}
