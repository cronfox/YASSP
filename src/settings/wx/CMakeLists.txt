cmake_minimum_required(VERSION 3.18)
project(yassp-wx LANGUAGES CXX)

add_library(yassp-wx SHARED bridge.cpp)
target_compile_features(yassp-wx PRIVATE cxx_std_17)
set_target_properties(yassp-wx PROPERTIES CXX_VISIBILITY_PRESET hidden VISIBILITY_INLINES_HIDDEN YES)

# The Windows SDK ships import libraries but no wx-config, and older
# FindwxWidgets modules do not know the wxWidgets 3.4 library names.
if(WIN32 AND wxWidgets_ROOT_DIR AND wxWidgets_LIB_DIR)
    find_library(wx_core wxmsw34u_core PATHS "${wxWidgets_LIB_DIR}" NO_DEFAULT_PATH NO_CMAKE_FIND_ROOT_PATH REQUIRED)
    find_library(wx_base wxbase34u PATHS "${wxWidgets_LIB_DIR}" NO_DEFAULT_PATH NO_CMAKE_FIND_ROOT_PATH REQUIRED)
    target_include_directories(yassp-wx SYSTEM PRIVATE "${wxWidgets_LIB_DIR}/mswu" "${wxWidgets_ROOT_DIR}/include")
    target_compile_definitions(yassp-wx PRIVATE WXUSINGDLL __WXMSW__ UNICODE _UNICODE)
    target_link_libraries(yassp-wx PRIVATE "${wx_core}" "${wx_base}")
else()
    find_package(wxWidgets 3.4 REQUIRED COMPONENTS core base)
    if(TARGET wxWidgets::wxWidgets)
        target_link_libraries(yassp-wx PRIVATE wxWidgets::wxWidgets)
    else()
        include(UsewxWidgets)
        target_link_libraries(yassp-wx PRIVATE ${wxWidgets_LIBRARIES})
    endif()
endif()

if(WIN32)
    set_target_properties(yassp-wx PROPERTIES PREFIX "")
else()
    # GTK grabs popup keys before wx can see them and supplies raw URI drops.
    find_package(PkgConfig REQUIRED)
    pkg_check_modules(GTK3 REQUIRED IMPORTED_TARGET gtk+-3.0)
    target_link_libraries(yassp-wx PRIVATE PkgConfig::GTK3)
endif()
