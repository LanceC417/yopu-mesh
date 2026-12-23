cmake_minimum_required(VERSION 3.5.0)
project(ymeshcore)

set(NATIVERENDER_ROOT_PATH ${CMAKE_CURRENT_SOURCE_DIR})

include_directories(
    ${NATIVERENDER_ROOT_PATH}
    ${NATIVERENDER_ROOT_PATH}/../../../../rust-core/include
)

add_library(ymeshcore SHARED ymeshcore_napi.cpp)

target_link_libraries(ymeshcore PUBLIC libace_napi.z.so)
target_link_libraries(ymeshcore PRIVATE
    ${NATIVERENDER_ROOT_PATH}/libs/arm64-v8a/libymesh_core.a
    libasset_ndk.z.so
    m
    dl
)
