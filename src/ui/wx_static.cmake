# Only the Linux static bridge owns a source build of wxWidgets. Follow the
# gitlinks, not the tip of the maintenance branch, and never force a checkout.
function(sync_submodules parent)
    set(fetch_option --no-fetch)
    foreach(path IN LISTS ARGN)
        set(child "${parent}/${path}")
        if(NOT EXISTS "${child}/.git")
            set(fetch_option "")
            continue()
        endif()
        execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${child}" diff --quiet --ignore-submodules=all HEAD --
            RESULT_VARIABLE dirty)
        if(NOT dirty STREQUAL "0")
            message(FATAL_ERROR "Cannot synchronize ${child}; check its Git state and preserve local changes first")
        endif()

        # A shallow checkout may already contain the target but have no ref
        # pointing at it. Git would attempt a network fetch even in that case.
        if(fetch_option)
            execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${parent}" rev-parse --verify ":${path}"
                OUTPUT_VARIABLE pin OUTPUT_STRIP_TRAILING_WHITESPACE RESULT_VARIABLE status)
            if(NOT status STREQUAL "0")
                message(FATAL_ERROR "Cannot resolve the submodule revision for ${path} in ${parent}")
            endif()
            execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${child}" cat-file -e "${pin}^{commit}"
                RESULT_VARIABLE missing ERROR_QUIET)
            if(NOT missing STREQUAL "0")
                set(fetch_option "")
            endif()
        endif()
    endforeach()
    execute_process(COMMAND "${GIT_EXECUTABLE}" -C "${parent}" submodule update
        --init --checkout --depth 1 --jobs 3 ${fetch_option} -- ${ARGN} RESULT_VARIABLE status)
    if(NOT status STREQUAL "0")
        message(FATAL_ERROR "Could not synchronize ${ARGN} in ${parent} to the pinned revisions")
    endif()
endfunction()

get_filename_component(yassp_root "${CMAKE_CURRENT_LIST_DIR}/../.." ABSOLUTE)
set(wx_source "${yassp_root}/vendor/wxWidgets")
# Source exports may supply all four trees without any Git metadata. Do not
# let Git discover an unrelated parent repository in that case.
if(EXISTS "${yassp_root}/.git")
    find_package(Git REQUIRED)
    sync_submodules("${yassp_root}" vendor/wxWidgets)
    sync_submodules("${wx_source}" src/jpeg 3rdparty/pcre 3rdparty/nanosvg)
endif()
foreach(file CMakeLists.txt docs/licence.txt src/jpeg/README 3rdparty/pcre/LICENCE.md 3rdparty/nanosvg/LICENSE.txt)
    if(NOT EXISTS "${wx_source}/${file}")
        message(FATAL_ERROR "Missing vendor/wxWidgets/${file}; supply the complete static SDK or use a Git checkout (see docs/usage.md)")
    endif()
endforeach()

set(wxBUILD_SHARED OFF CACHE BOOL "" FORCE)
set(wxBUILD_PIC ON CACHE BOOL "" FORCE)
set(wxBUILD_TOOLKIT gtk3 CACHE STRING "" FORCE)
set(wxBUILD_INSTALL OFF CACHE BOOL "" FORCE)
# Avoid distro-specific JPEG sonames, the optional PCRE2-32 runtime and
# libraries selected just because their SDK is present on the builder.
foreach(feature LIBJPEG REGEX NANOSVG)
    set(wxUSE_${feature} builtin CACHE STRING "" FORCE)
endforeach()
# Retry system dependencies on every configure, even after a cached fallback.
foreach(feature EXPAT LIBPNG ZLIB)
    set(wxUSE_${feature} sys CACHE STRING "" FORCE)
endforeach()
foreach(feature LIBTIFF LIBWEBP LIBSDL LIBNOTIFY APPINDICATOR LIBMSPACK
                LIBGNOMEVFS XTEST DETECT_SM SECRETSTORE SPELLCHECK WEBVIEW WEBREQUEST MEDIACTRL STC OPENGL)
    set(wxUSE_${feature} OFF CACHE BOOL "" FORCE)
endforeach()
add_subdirectory("${wx_source}" wxWidgets EXCLUDE_FROM_ALL)
# Link only core and base, not the SDK's aggregate wxWidgets target.
target_link_libraries(yassp-wx PRIVATE wx::core wx::base)
target_link_options(yassp-wx PRIVATE -static-libstdc++ -static-libgcc -Wl,--exclude-libs,ALL)
