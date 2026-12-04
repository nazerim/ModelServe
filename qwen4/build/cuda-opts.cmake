# sm_86 (RTX 3080) + sm_120a (RTX 5070 Ti); adds the mixed K q8_0 / V q4_0 FlashAttention kernel.
set(CMAKE_CUDA_ARCHITECTURES "86;120a" CACHE STRING "cuda archs" FORCE)
set(GGML_CUDA_FA_QUANTS "q4_0-q4_0;q8_0-q8_0;q8_0-q4_0;f16-f16;bf16-bf16;f8_e4m3-f8_e4m3" CACHE STRING "fa quants" FORCE)
