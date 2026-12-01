cmake_minimum_required(VERSION 3.22)
project(lzkj_vcam_dylib LANGUAGES C)

set(CMAKE_C_STANDARD 11)

if(NOT DEFINED IOS_ARCH)
    set(IOS_ARCH "arm64" CACHE STRING "iOS arch (arm64 for device)")
endif()
if(NOT DEFINED MIN_IOS_VER)
    set(MIN_IOS_VER "15.0" CACHE STRING "Minimum iOS version")
endif()

execute_process(
    COMMAND xcrun --sdk iphoneos --show-sdk-path
    OUTPUT_VARIABLE IOS_SDK_PATH OUTPUT_STRIP_TRAILING_WHITESPACE
    RESULT_VARIABLE _sdk_rc
)
if(NOT _sdk_rc EQUAL 0)
    message(FATAL_ERROR "Cannot find iphoneos SDK")
endif()

message(STATUS "iOS SDK: ${IOS_SDK_PATH}")
message(STATUS "Arch:    ${IOS_ARCH}")
message(STATUS "Min iOS: ${MIN_IOS_VER}")

# iOS 交叉编译配置
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_OSX_SYSROOT "${IOS_SDK_PATH}")
set(CMAKE_OSX_ARCHITECTURES "${IOS_ARCH}")
set(CMAKE_OSX_DEPLOYMENT_TARGET "${MIN_IOS_VER}")

# 只编 .c 文件（iOS SDK 26.5 的 Foundation.h 有 bug 导致 .m 编不过，先验证 C 能过）
file(GLOB DYLIB_SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/src/*.c")

add_library(lzkj_vcam SHARED ${DYLIB_SOURCES})

target_include_directories(lzkj_vcam PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
)

# C 级别 iOS 框架（纯 C API，不依赖 Foundation）
target_link_libraries(lzkj_vcam PRIVATE
    "-framework CoreMedia"
    "-framework CoreVideo"
    "-framework CoreFoundation"
    "-framework AudioToolbox"
    "-framework QuartzCore"
    "-framework VideoToolbox"
    "-lpthread"
)

target_compile_options(lzkj_vcam PRIVATE
    -O3
    -fPIC
    -Wall
    -Wno-unused-parameter
)

target_link_options(lzkj_vcam PRIVATE
    "-Wl,-undefined,dynamic_lookup"
    "-Wl,-dead_strip"
)

set_target_properties(lzkj_vcam PROPERTIES
    OUTPUT_NAME "lzkj_vcam"
    POSITION_INDEPENDENT_CODE ON
    MACOSX_BUNDLE OFF
)
