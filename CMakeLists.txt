cmake_minimum_required(VERSION 3.20)
project(AutoCodepage VERSION 1.0.0 LANGUAGES CXX OBJCXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_OBJCXX_STANDARD 17)
set(CMAKE_CXX_VISIBILITY_PRESET hidden)
set(CMAKE_OSX_DEPLOYMENT_TARGET "11.0")
set(CMAKE_OSX_ARCHITECTURES "arm64;x86_64")
if(NOT CMAKE_BUILD_TYPE)
    set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

# Host plugin interface + Scintilla (read-only; NO host changes)
set(NPP_MACOS_DIR      "${CMAKE_SOURCE_DIR}/../../notepad-plus-plus-macos")
set(NPP_PLUGIN_INCLUDE "${NPP_MACOS_DIR}/src")
set(SCINTILLA_INCLUDE  "${NPP_MACOS_DIR}/scintilla/include")

add_library(AutoCodepage SHARED src/AutoCodepage.mm)
target_include_directories(AutoCodepage PRIVATE ${NPP_PLUGIN_INCLUDE} ${SCINTILLA_INCLUDE})
target_link_libraries(AutoCodepage PRIVATE "-framework Cocoa")
target_compile_options(AutoCodepage PRIVATE
    -Wall -Wno-unused-parameter -fvisibility=hidden
    $<$<COMPILE_LANGUAGE:OBJCXX>:-fobjc-arc>)
set_target_properties(AutoCodepage PROPERTIES PREFIX "" SUFFIX ".dylib")
target_link_options(AutoCodepage PRIVATE "-Wl,-current_version,${PROJECT_VERSION}")

# Install (real plugins dir). The original plugin has NO toolbar icon, so none is
# shipped. The "Read some infos" About link opens the bundled doc in resources/.
set(PLUGIN_INSTALL_DIR "$ENV{HOME}/Library/Application Support/Nextpad++/plugins/AutoCodepage")
install(TARGETS AutoCodepage DESTINATION "${PLUGIN_INSTALL_DIR}")
install(FILES "${CMAKE_SOURCE_DIR}/resources/AutoCodepage.txt"
        DESTINATION "${PLUGIN_INSTALL_DIR}/resources")
