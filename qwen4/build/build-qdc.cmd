@echo off
REM Qwen4 build: llama.cpp b12988 + disk-cache fork + q8_0-q4_0 FlashAttention kernel.
REM Usage: build-qdc.cmd [13.4|13.5]   Source: C:\ModelServe\qwen4-build\src
setlocal
set ROOT=C:\ModelServe\qwen4-build
set TEMP=%ROOT%\tmp
set TMP=%ROOT%\tmp
set CUDAVER=%1
if "%CUDAVER%"=="" set CUDAVER=13.4
set CUDAHOME=C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v%CUDAVER%
if not exist "%CUDAHOME%\bin\nvcc.exe" (echo no nvcc in %CUDAHOME% & exit /b 2)
set CUDA_PATH=%CUDAHOME%
set PATH=%CUDAHOME%\bin;%PATH%
set VS=C:\Program Files\Microsoft Visual Studio\2022\Community
set CMK=C:\ModelServe\spike\_x\cmake-4.4.3-windows-x86_64\bin\cmake.exe
call "%VS%\VC\Auxiliary\Build\vcvars64.bat" >nul
if errorlevel 1 (echo vcvars failed & exit /b 3)
set PATH=%VS%\Common7\IDE\CommonExtensions\Microsoft\CMake\Ninja;%PATH%
set BLD=%ROOT%\build-%CUDAVER%
"%CMK%" -C "%ROOT%\cuda-opts.cmake" -S "%ROOT%\src" -B "%BLD%" -G "Ninja Multi-Config" -DCMAKE_CUDA_COMPILER="%CUDAHOME:\=/%/bin/nvcc.exe" -DGGML_CUDA=ON -DLLAMA_CURL=OFF -DLLAMA_BUILD_TESTS=ON -DCMAKE_POLICY_VERSION_MINIMUM=3.5
if errorlevel 1 (echo CONFIGURE_FAILED & exit /b 4)
"%CMK%" --build "%BLD%" --config Release --target llama-server llama-perplexity -j 8
if errorlevel 1 (echo BUILD_FAILED & exit /b 5)
for %%D in ("%CUDAHOME%\bin\x64" "%CUDAHOME%\bin" "C:\ModelServe\qwen4\llama") do (
  for %%F in ("%%~D\cudart64_*.dll" "%%~D\cublas64_*.dll" "%%~D\cublasLt64_*.dll" "%%~D\nvcudart_hybrid64.dll") do (
    if exist "%%~fF" if not exist "%BLD%\bin\Release\%%~nxF" copy /Y "%%~fF" "%BLD%\bin\Release\" >nul
  )
)
"%BLD%\bin\Release\llama-server.exe" --version
echo QDC_BUILD_OK
