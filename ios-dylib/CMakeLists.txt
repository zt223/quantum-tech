cmake_minimum_required(VERSION 3.22)
project(lzkj_vcam_dylib LANGUAGES C OBJC)

set(CMAKE_C_STANDARD 11)

if(NOT DEFINED IOS_ARCH)
    set(IOS_ARCH "arm64" CACHE STRING "iOS arch (arm64 for device)")
endif()
if(NOT DEFINED MIN_IOS_VER)
    set(MIN_IOS_VER "15.0" CACHE STRING "Minimum iOS version")
endif()

# 自动找 SDK
execute_process(
    COMMAND xcrun --sdk iphoneos --show-sdk-path
    OUTPUT_VARIABLE IOS_SDK_PATH OUTPUT_STRIP_TRAILING_WHITESPACE
    RESULT_VARIABLE _sdk_rc
)
if(NOT _sdk_rc EQUAL 0)
    message(FATAL_ERROR "Cannot find iphoneos SDK. Install Xcode first.")
endif()

message(STATUS "iOS SDK: ${IOS_SDK_PATH}")
message(STATUS "Arch:    ${IOS_ARCH}")
message(STATUS "Min iOS: ${MIN_IOS_VER}")

# 告诉 CMake 这是 iOS 交叉编译
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_OSX_SYSROOT "${IOS_SDK_PATH}")
set(CMAKE_OSX_ARCHITECTURES "${IOS_ARCH}")
set(CMAKE_OSX_DEPLOYMENT_TARGET "${MIN_IOS_VER}")

# 让 CMake 知道 iOS 没有 shared library 链接步骤（dylib 特判）
set(CMAKE_SHARED_LIBRARY_SUFFIX ".dylib")
set(CMAKE_SHARED_MODULE_SUFFIX ".dylib")

# 源文件
file(GLOB DYLIB_SOURCES
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.c"
    "${CMAKE_CURRENT_SOURCE_DIR}/src/*.m"
)

add_library(lzkj_vcam SHARED ${DYLIB_SOURCES})

target_include_directories(lzkj_vcam PRIVATE
    "${CMAKE_CURRENT_SOURCE_DIR}/include"
)

# iOS 系统框架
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
    "-lpthread"
)

# ObjC ARC + 基础警告
target_compile_options(lzkj_vcam PRIVATE
    -fobjc-arc
    -fPIC
    -Wall
    -Wno-unused-parameter
)

# -undefined dynamic_lookup: 让 substrate 符号运行时再找
target_link_options(lzkj_vcam PRIVATE
    "-Wl,-undefined,dynamic_lookup"
    "-Wl,-dead_strip"
)

set_target_properties(lzkj_vcam PROPERTIES
    OUTPUT_NAME "lzkj_vcam"
    POSITION_INDEPENDENT_CODE ON
    MACOSX_BUNDLE OFF
)
