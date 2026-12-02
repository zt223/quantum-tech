cmake_minimum_required(VERSION 3.20)

# iOS 交叉编译：必须在 project() 之前从命令行拿到 CMAKE_SYSTEM_NAME
if(NOT CMAKE_SYSTEM_NAME STREQUAL "iOS")
    message(FATAL_ERROR
        "请用以下方式配置（CMAKE_SYSTEM_NAME 必须在 project() 前生效）：\n"
        "  cmake -S . -B build \\\n"
        "        -DCMAKE_SYSTEM_NAME=iOS \\\n"
        "        -DCMAKE_OSX_ARCHITECTURES=arm64 \\\n"
        "        -DCMAKE_OSX_SYSROOT=iphoneos \\\n"
        "        -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \\\n"
        "        -DCMAKE_BUILD_TYPE=Release")
endif()

# 只编 arm64 —— arm64e 的 PAC 指针认证与 zsign/全能签 不兼容
# 抖音 App 本身是 arm64 (App Store 不允许 arm64e)，不需要 arm64e 切片
project(lzkj_vcam_dylib LANGUAGES C OBJC)

set(CMAKE_C_STANDARD 11)

file(GLOB DYLIB_SOURCES
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.c"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.m"
)

add_library(lzkj_vcam SHARED ${DYLIB_SOURCES})

target_include_directories(lzkj_vcam PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
)

target_link_libraries(lzkj_vcam PRIVATE
    "-framework Foundation"
    "-framework AVFoundation"
    "-framework VideoToolbox"
    "-framework CoreMedia"
    "-framework CoreVideo"
    "-framework CoreFoundation"
    "-framework AudioToolbox"
    "-framework QuartzCore"
    "-framework CoreGraphics"
    "-framework UIKit"
    "-framework PhotosUI"
)

target_compile_options(lzkj_vcam PRIVATE
    -O2
    -fPIC
    -Wall
    -Wno-unused-parameter
    -Wno-deprecated-declarations
    $<$<COMPILE_LANGUAGE:OBJC>:-fobjc-arc>
)

# 注入到宿主 App 后，substrate 等符号由宿主进程解析
# 关键：加 -no_dead_strip_inits_and_terms 防止 constructor 被 strip！
# 之前版本 constructor 可能被剥离 → dylib 被加载但不初始化 → 黑屏无 hook
target_link_options(lzkj_vcam PRIVATE
    "-Wl,-not_for_dyld_shared_cache"
    "-Wl,-no_dead_strip_inits_and_terms"
    "-Wl,-ObjC"
)

# 产物文件名 + install_name 必须与四海原版完全一致
set_target_properties(lzkj_vcam PROPERTIES
    OUTPUT_NAME "VCamLocalVideoV2_13_stream_base"
    PREFIX ""
    INSTALL_NAME_DIR "/usr/lib"
    POSITION_INDEPENDENT_CODE ON
    MACOSX_BUNDLE OFF
)
