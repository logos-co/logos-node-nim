cmake_minimum_required(VERSION 3.24)
project(probe_module LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

find_package(LogosSdk REQUIRED)

add_library(probe_module SHARED
  "${LOGOS_GENERATED_DIR}/probe_module_module.cpp"
  src/probe_impl.cpp)
target_include_directories(probe_module PRIVATE "${LOGOS_GENERATED_DIR}")
target_compile_options(probe_module PRIVATE -Wall -Wextra -Wpedantic -Werror)

logos_configure_module_target(
  TARGET probe_module
  EXPORTS_MAP "${LOGOS_GENERATED_DIR}/probe_module.map"
  EXPORTS_EXP "${LOGOS_GENERATED_DIR}/probe_module.exp"
  PLACEMENT "${LOGOS_PLACEMENT}"
)
