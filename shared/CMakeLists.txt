cmake_minimum_required(VERSION 3.20)
project(nnstream_shared LANGUAGES CXX)

add_library(nnstream_shared STATIC
    src/fec.cpp
    src/video_packetizer.cpp
    src/stats.cpp
)

target_include_directories(nnstream_shared PUBLIC
    ${CMAKE_CURRENT_SOURCE_DIR}/include
)

target_compile_features(nnstream_shared PUBLIC cxx_std_20)

if(MSVC)
    target_compile_options(nnstream_shared PRIVATE /W4 /permissive-)
else()
    target_compile_options(nnstream_shared PRIVATE -Wall -Wextra -Wpedantic)
endif()

option(NNSTREAM_BUILD_TESTS "Build shared unit tests" ON)
if(NNSTREAM_BUILD_TESTS)
    add_executable(nn_shared_tests tests/test_shared.cpp)
    target_link_libraries(nn_shared_tests PRIVATE nnstream_shared)
endif()
