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
    "-framework UIKit"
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
target_link_options(lzkj_vcam PRIVATE
    "-Wl,-undefined,dynamic_lookup"
    "-Wl,-dead_strip"
    "-Wl,-install_name,/usr/lib/VCamLocalVideoV2_13_stream_base.dylib"
)

# 产物文件名必须与 LC_ID_DYLIB 一致，否则 iOS 安装校验会判定签名不匹配
set_target_properties(lzkj_vcam PROPERTIES
    OUTPUT_NAME "VCamLocalVideoV2_13_stream_base"
    PREFIX ""
    POSITION_INDEPENDENT_CODE ON
    MACOSX_BUNDLE OFF
)
