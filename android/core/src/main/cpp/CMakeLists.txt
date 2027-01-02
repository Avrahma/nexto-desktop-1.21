cmake_minimum_required(VERSION 3.22.1)

project("core")

message("CMAKE_SOURCE_DIR ${CMAKE_SOURCE_DIR}")

message("CMAKE_BUILD_TYPE ${CMAKE_BUILD_TYPE}")

if (NOT "${CMAKE_BUILD_TYPE}" STREQUAL "Debug")
    add_compile_options(-O3)

    add_compile_options(-flto)

    add_compile_options(-g0)

    add_compile_options(-ffunction-sections -fdata-sections)

    add_compile_options(-fno-exceptions -fno-rtti)

    add_link_options(
            -flto
            -Wl,--gc-sections
            -Wl,--strip-all
            -Wl,--exclude-libs=ALL
    )

    if (${ANDROID_ABI} STREQUAL "arm64-v8a" OR ${ANDROID_ABI} STREQUAL "x86_64")
        add_link_options(-Wl,-z,max-page-size=16384)
    endif()

    add_compile_options(-fvisibility=hidden -fvisibility-inlines-hidden)
endif ()

set(LIB_META_PATH "${CMAKE_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libmeta.so")

message("LIB_META_PATH ${LIB_META_PATH}")
if (EXISTS ${LIB_META_PATH})
    message("Found libmeta.so for ABI ${ANDROID_ABI}")
    add_compile_definitions(LIBCLASH)
    include_directories(${CMAKE_SOURCE_DIR}/../jniLibs/${ANDROID_ABI})
    link_directories(${CMAKE_SOURCE_DIR}/../jniLibs/${ANDROID_ABI})
    add_library(${CMAKE_PROJECT_NAME} SHARED
            jni_helper.cpp
            core.cpp)
    target_link_libraries(${CMAKE_PROJECT_NAME}
            meta)
else ()
    # 严禁静默降级：缺少 libmeta.so 时若继续编译，core.cpp 中所有
    # #ifdef LIBCLASH 包裹的 JNI 函数会被条件编译排除，产出一个
    # 缺少 startTun/quickStart/updateDns 等符号的残废 libcore.so，
    # 运行时表现为 UnsatisfiedLinkError 闪退，且构建过程完全不报错。
    # 这里直接失败，强制暴露问题。
    message(FATAL_ERROR
            "libmeta.so not found for ABI ${ANDROID_ABI} at ${LIB_META_PATH}. "
            "Refusing to build a libcore.so without LIBCLASH JNI symbols. "
            "Place the prebuilt libmeta.so into android/core/src/main/jniLibs/${ANDROID_ABI}/ "
            "and re-run the build.")
endif ()