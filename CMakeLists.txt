# claude-hud-c. Configure with clang (the GNU-style driver, not clang-cl) and build out of the source tree:
#   cmake -S <SourceDir> -B <BuildDir> -G Ninja -DCMAKE_C_COMPILER=<Clang>
#   cmake --build <BuildDir>                  also runs the tests, see HUD_TEST_AFTER_BUILD at the end
#   ctest --test-dir <BuildDir>               runs them on their own
# Outputs in <BuildDir>, with .exe on Windows; <ProjectName> is the project's name, see the targets at the end:
# release/<ProjectName> (install this one), trace/<ProjectName> (not built by default), <ProjectName>-test,
# <ProjectName>-test-nostate (unless HUD_TEST_NOSTATE is off, see below) and <ProjectName>-runner (for test/),
# fake-jj/jj and test-tools/bytes (test helpers).
# Windows, Linux and macOS; the platform layer is chosen below.
cmake_minimum_required(VERSION 3.28)
# CMake's Windows support for clang insists on a resource compiler although nothing here uses one; take LLVM's,
# from beside the given clang, when none is named.
if(CMAKE_HOST_WIN32 AND CMAKE_C_COMPILER AND NOT CMAKE_RC_COMPILER)
  get_filename_component(_llvm_bin ${CMAKE_C_COMPILER} DIRECTORY)
  if(EXISTS ${_llvm_bin}/llvm-rc.exe)
    set(CMAKE_RC_COMPILER ${_llvm_bin}/llvm-rc.exe CACHE FILEPATH "Resource compiler")
  endif()
endif()
project(claude-hud-c LANGUAGES C)

# The sources use C23 (nullptr, constexpr, typeof) that MSVC's cl does not accept, and every flag below is
# clang's GNU-style spelling.
if(NOT CMAKE_C_COMPILER_ID STREQUAL "Clang" OR NOT CMAKE_C_COMPILER_FRONTEND_VARIANT STREQUAL "GNU")
  message(FATAL_ERROR "claude-hud-c builds with clang's GNU-style driver; this is ${CMAKE_C_COMPILER_ID} (${CMAKE_C_COMPILER_FRONTEND_VARIANT})")
endif()

# Every flag is chosen below, per target. CMake's per-configuration defaults (-O0 -g for Debug, -DNDEBUG for
# Release), its default Windows libraries and its runtime-library selection would all change the program.
foreach(v CMAKE_C_FLAGS CMAKE_EXE_LINKER_FLAGS CMAKE_C_STANDARD_LIBRARIES)
  set(${v} "")
endforeach()
foreach(config DEBUG RELEASE RELWITHDEBINFO MINSIZEREL)
  set(CMAKE_C_FLAGS_${config} "")
  set(CMAKE_EXE_LINKER_FLAGS_${config} "")
endforeach()
set(CMAKE_MSVC_RUNTIME_LIBRARY "")
set(CMAKE_MSVC_DEBUG_INFORMATION_FORMAT "")
# The default rule also embeds a manifest and asks for an import library and a PDB; none of them is wanted.
set(CMAKE_C_LINK_EXECUTABLE "<CMAKE_C_COMPILER> <FLAGS> <CMAKE_C_LINK_FLAGS> <LINK_FLAGS> <OBJECTS> -o <TARGET> <LINK_LIBRARIES>")

# compile_flags.txt is what the editor (clangd) parses with: the language standard and the flags that change how
# the sources parse. The build reads the same file, so the two cannot drift.
file(STRINGS compile_flags.txt HUD_PARSE_FLAGS)
list(TRANSFORM HUD_PARSE_FLAGS REPLACE "^-I(.+)$" "-I${CMAKE_CURRENT_SOURCE_DIR}/\\1")

# -O3      runs on every status line refresh, so speed first; no -march=native, the executable must run on
#          other machines
# -Werror  warnings are dealt with at build time, never installed
set(HUD_WARN -Wall -Wextra -Werror -Wno-unused-parameter -Wno-missing-field-initializers)
set(HUD_COMPILE ${HUD_PARSE_FLAGS} -O3 ${HUD_WARN})

set(HUD_APP_SOURCES
  src/base.c src/config.c src/data.c src/transcript.c src/transcript-state.c src/render.c src/vcs.c src/hud.c)
set(HUD_VENDOR_SOURCES vendor/yyjson.c vendor/utf8proc.c)
set(HUD_SOURCES ${HUD_APP_SOURCES} ${HUD_VENDOR_SOURCES})

if(WIN32)
  # No C runtime: its start-up costs every refresh about 0.8 ms. src/crt.c supplies the C library functions
  # the program, yyjson, utf8proc and compiler-generated code call (memcpy, memset, __chkstk and so on); the
  # entry point is hud_start in os-win32.c.
  #
  # crt.c is compiled on its own to assembly, the assembly is checked, and that same file is what gets linked:
  #   -ffreestanding  the compiler no longer recognises loops as library calls; otherwise the zeroing loop in
  #                   memset could become a call to memset itself, an endless loop that only shows once some
  #                   change makes the compiler emit it
  #   -fno-lto        the checked assembly must be the final code, not something link-time optimisation rewrites
  # The check (cmake/CheckCrtAsm.cmake): every call and jump, x86-64 or ARM64, goes to a local label or through
  # __imp_ to a system DLL. Any other target could lead back to the function itself, and a tail call is a jump
  # too, so "does not jump to itself" would not be enough.
  set(HUD_CRT_ASM ${CMAKE_CURRENT_BINARY_DIR}/crt.s)
  # A cross build (CMAKE_C_COMPILER_TARGET) has to reach this hand-written compile too, or crt.s comes out
  # for the host.
  set(HUD_CRT_TARGET "")
  if(CMAKE_C_COMPILER_TARGET)
    set(HUD_CRT_TARGET --target=${CMAKE_C_COMPILER_TARGET})
  endif()
  add_custom_command(OUTPUT ${HUD_CRT_ASM}
    COMMAND ${CMAKE_C_COMPILER} ${HUD_CRT_TARGET} ${HUD_PARSE_FLAGS} -O3 -Wall -Wextra -Werror -ffreestanding -fno-lto -S ${CMAKE_CURRENT_SOURCE_DIR}/src/crt.c -o ${HUD_CRT_ASM}
    COMMAND ${CMAKE_COMMAND} -DASM=${HUD_CRT_ASM} -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/CheckCrtAsm.cmake
    DEPENDS src/crt.c ${CMAKE_CURRENT_SOURCE_DIR}/cmake/CheckCrtAsm.cmake
    COMMAND_EXPAND_LISTS VERBATIM)
  set_source_files_properties(${HUD_CRT_ASM} PROPERTIES EXTERNAL_OBJECT TRUE GENERATED TRUE)
  set(HUD_PLATFORM_SOURCES src/os-win32.c ${HUD_CRT_ASM})

  # -nostdlib -Wl,/nodefaultlib  no C runtime. -nostdlib alone is not enough: clang records libcmt as a default
  #              library in every object and the linker would still pull it in; /nodefaultlib makes it ignore
  #              all of them, so a function crt.c lacks is a link error instead of being filled in from the CRT
  # -lkernel32   -nostdlib drops kernel32's import library too. bcrypt is not linked: the output speed cache
  #              names its files by SHA-256, and base.c loads bcrypt on the first hash; loading it at start-up
  #              would cost every refresh about 0.7 ms
  # /entry:hud_start      without the CRT there is no CRT start-up function
  # /subsystem:console    the linker cannot infer it when the entry point is not main; stdin and stdout need a
  #                       console program's standard handles
  set(HUD_PLATFORM_LINK -nostdlib LINKER:/nodefaultlib LINKER:/entry:hud_start LINKER:/subsystem:console)
  set(HUD_PLATFORM_LIBS kernel32)

  # Each executable may import from KERNEL32 only, with no delay imports: every further DLL is one more load on
  # every start, silently.
  get_filename_component(HUD_LLVM_BIN ${CMAKE_C_COMPILER} DIRECTORY)
  find_program(HUD_LLVM_READOBJ llvm-readobj HINTS ${HUD_LLVM_BIN} NO_DEFAULT_PATH REQUIRED)
  set(HUD_IMPORT_CHECK ${CMAKE_COMMAND} -DREADOBJ=${HUD_LLVM_READOBJ} -DALLOWED=KERNEL32.dll)
elseif(UNIX)
  # Linux and macOS, on the C library. No import check: the libraries are the system's own.
  # -lm          floor, fmod and the like live in libm on Linux
  # -static-pie  Linux, the executables only: loading glibc and resolving its symbols took about a quarter
  #              of a refresh that resumes. PIE keeps address randomisation. Of what needs glibc's shared
  #              modules, only getpwuid is called, by os_home when HOME is unset: a user found only through an
  #              NSS module other than files then has glibc load that module from the system, which works only
  #              when it comes from the glibc version the build used. macOS links nothing statically
  set(HUD_PLATFORM_SOURCES src/os-posix.c)
  set(HUD_PLATFORM_LINK "")
  if(CMAKE_SYSTEM_NAME STREQUAL "Linux")
    set(HUD_PLATFORM_LINK -static-pie)
  endif()
  set(HUD_PLATFORM_LIBS m)
  set(HUD_IMPORT_CHECK "")
else()
  message(FATAL_ERROR "claude-hud-c has a platform layer for Windows (src/os-win32.c) and POSIX (src/os-posix.c) only")
endif()

# A cache file (a saved parse state, for one) is taken up only by the build that wrote it, told apart by the
# time base.c was compiled (HUD_BUILD). An incremental build has to recompile that file whenever any source
# changes, or the new build would take up files the old one saved.
file(GLOB HUD_HEADERS CONFIGURE_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/src/*.h ${CMAKE_CURRENT_SOURCE_DIR}/vendor/*.h)
set(HUD_ALL_SOURCES ${HUD_SOURCES} ${HUD_PLATFORM_SOURCES})
list(FILTER HUD_ALL_SOURCES INCLUDE REGEX "\\.c$")
list(TRANSFORM HUD_ALL_SOURCES PREPEND ${CMAKE_CURRENT_SOURCE_DIR}/)
set_source_files_properties(src/base.c PROPERTIES OBJECT_DEPENDS "${HUD_ALL_SOURCES};${HUD_HEADERS}")

# The vendored libraries read none of the macros below, so every executable links the same objects of them,
# compiled once: they are the largest sources.
add_library(hud-vendor OBJECT ${HUD_VENDOR_SOURCES})
target_compile_options(hud-vendor PRIVATE ${HUD_COMPILE} -flto)

# One executable per variant, from the same sources, differing only in compile-time macros:
#   HUD_C_TEST                 test build: frozen clock and memory figures, no run time on the last line,
#                              unreproduced input reported with exit code 3
#   HUD_C_TRACE                trace build: also logs every refresh and captures its stdin beside itself
#   HUD_C_NO_TRANSCRIPT_STATE  no saved parse state, every refresh parses from the start; compiled into one
#                              test build so the macro nobody uses day to day cannot rot
# -flto -fuse-ld=lld  cross-file inlining at link time (base.c's small string and JSON helpers are called
#                     character by character everywhere); clang's LTO needs lld
function(hud_executable target output_name output_dir)
  add_executable(${target} ${HUD_APP_SOURCES} $<TARGET_OBJECTS:hud-vendor> ${HUD_PLATFORM_SOURCES})
  target_compile_options(${target} PRIVATE ${HUD_COMPILE} -flto)
  target_compile_definitions(${target} PRIVATE ${ARGN})
  target_link_options(${target} PRIVATE -flto -fuse-ld=lld ${HUD_PLATFORM_LINK})
  target_link_libraries(${target} PRIVATE ${HUD_PLATFORM_LIBS})
  set_target_properties(${target} PROPERTIES OUTPUT_NAME ${output_name} RUNTIME_OUTPUT_DIRECTORY ${output_dir})
  if(HUD_IMPORT_CHECK)
    add_custom_command(TARGET ${target} POST_BUILD COMMAND ${HUD_IMPORT_CHECK} -DEXE=$<TARGET_FILE:${target}> -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/CheckImports.cmake VERBATIM)
  endif()
endfunction()

hud_executable(claude-hud-c claude-hud-c ${CMAKE_CURRENT_BINARY_DIR}/release)
hud_executable(claude-hud-c-trace claude-hud-c ${CMAKE_CURRENT_BINARY_DIR}/trace HUD_C_TRACE)
set_target_properties(claude-hud-c-trace PROPERTIES EXCLUDE_FROM_ALL TRUE)
hud_executable(claude-hud-c-test claude-hud-c-test ${CMAKE_CURRENT_BINARY_DIR} HUD_C_TEST)
# HUD_TEST_NOSTATE: only the tests with a process per refresh (HUD_TEST_PROCESS=1) run that build; the runner
# has a switch of its own for it. Off, a build that never runs them skips one link.
option(HUD_TEST_NOSTATE "Build the test build without parse state" ON)
set(HUD_NOSTATE_TARGET "")
if(HUD_TEST_NOSTATE)
  hud_executable(claude-hud-c-test-nostate claude-hud-c-test-nostate ${CMAKE_CURRENT_BINARY_DIR} HUD_C_TEST
                 HUD_C_NO_TRANSCRIPT_STATE)
  set(HUD_NOSTATE_TARGET claude-hud-c-test-nostate)
endif()
# The test runner (test/runner.c): the test build running a group's refreshes in one process.
hud_executable(claude-hud-c-runner claude-hud-c-runner ${CMAKE_CURRENT_BINARY_DIR} HUD_C_TEST HUD_C_RUNNER)
target_sources(claude-hud-c-runner PRIVATE test/runner.c)
target_include_directories(claude-hud-c-runner PRIVATE src)
# Its sources once more, as plain objects for cmake/CheckRunnerStatics.cmake: -O0 keeps every static under
# its own name, and on ELF without position-independent code tables of constant pointers stay read-only.
add_library(hud-runner-statics OBJECT ${HUD_SOURCES} ${HUD_PLATFORM_SOURCES} test/runner.c)
target_compile_options(hud-runner-statics PRIVATE ${HUD_PARSE_FLAGS} -O0 ${HUD_WARN} $<$<PLATFORM_ID:Linux>:-fno-pic>)
target_compile_definitions(hud-runner-statics PRIVATE HUD_C_TEST HUD_C_RUNNER)
target_include_directories(hud-runner-statics PRIVATE src)
# Beside the clang given or the one it links to; distributions name theirs after the version.
get_filename_component(HUD_LLVM_DIR ${CMAKE_C_COMPILER} DIRECTORY)
get_filename_component(HUD_LLVM_REAL ${CMAKE_C_COMPILER} REALPATH)
get_filename_component(HUD_LLVM_REAL ${HUD_LLVM_REAL} DIRECTORY)
string(REGEX MATCH "^[0-9]+" HUD_LLVM_MAJOR "${CMAKE_C_COMPILER_VERSION}")
find_program(HUD_LLVM_NM NAMES llvm-nm llvm-nm-${HUD_LLVM_MAJOR} HINTS ${HUD_LLVM_DIR} ${HUD_LLVM_REAL} NO_DEFAULT_PATH
             REQUIRED)
set(HUD_STATICS_STAMP ${CMAKE_CURRENT_BINARY_DIR}/runner-statics.stamp)
if(WIN32)
  set(HUD_STATICS_PLATFORM win32)
else()
  set(HUD_STATICS_PLATFORM posix)
endif()
add_custom_command(OUTPUT ${HUD_STATICS_STAMP}
  COMMAND ${CMAKE_COMMAND} -DNM=${HUD_LLVM_NM} "-DOBJECTS=$<JOIN:$<TARGET_OBJECTS:hud-runner-statics>,$<COMMA>>"
          -DLIST=${CMAKE_CURRENT_SOURCE_DIR}/test/runner-statics.txt -DPLATFORM=${HUD_STATICS_PLATFORM}
          -DSTAMP=${HUD_STATICS_STAMP} -P ${CMAKE_CURRENT_SOURCE_DIR}/cmake/CheckRunnerStatics.cmake
  DEPENDS $<TARGET_OBJECTS:hud-runner-statics> test/runner-statics.txt cmake/CheckRunnerStatics.cmake
  COMMENT "Checking the runner's statics" VERBATIM)
add_custom_target(hud-runner-statics-check DEPENDS ${HUD_STATICS_STAMP})
add_dependencies(claude-hud-c-runner hud-runner-statics-check)

# The jj stand-in for the vcs cases and test/compare/fuzz.mjs. A test double, so it links the C runtime like any
# program.
add_executable(fake-jj test/fake-jj.c)
target_compile_options(fake-jj PRIVATE -std=c23 -O2 -Wall -Wextra -Werror)
set_target_properties(fake-jj PROPERTIES OUTPUT_NAME jj RUNTIME_OUTPUT_DIRECTORY ${CMAKE_CURRENT_BINARY_DIR}/fake-jj MSVC_RUNTIME_LIBRARY MultiThreaded)

# The byte-exact file work of the test drivers, which CMake cannot do itself (see test/bytes.c). A test helper
# like fake-jj.
add_executable(hud-bytes test/bytes.c)
target_compile_options(hud-bytes PRIVATE -std=c23 -O2 -Wall -Wextra -Werror)
# The Microsoft C library marks fopen deprecated in favour of its own fopen_s, which other platforms lack.
target_compile_definitions(hud-bytes PRIVATE $<$<PLATFORM_ID:Windows>:_CRT_SECURE_NO_WARNINGS>)
set_target_properties(hud-bytes PROPERTIES OUTPUT_NAME bytes RUNTIME_OUTPUT_DIRECTORY ${CMAKE_CURRENT_BINARY_DIR}/test-tools MSVC_RUNTIME_LIBRARY MultiThreaded)
# The test helpers run on the build machine even when the build is for another architecture (macOS x64 built
# on Apple silicon): they are not released, and under Rosetta each start of one costs several times as much.
if(APPLE)
  set_target_properties(fake-jj hud-bytes PROPERTIES OSX_ARCHITECTURES ${CMAKE_HOST_SYSTEM_PROCESSOR})
endif()

# The tests, each group a ctest test of its own (the cache group one per section, vcs one per case), all run
# with CMake alone (no node, no upstream source), so a build anywhere and CI run the same ones:
#   <Group>  each directory under test/cases: the test build against upstream's recorded output (test/run.cmake)
#   cache    resuming from the saved parse state against a full parse (test/cache.cmake), as cache-<Section>
#   smoke    one refresh with a fixed config at the real clock: the release build must agree with the test build.
#            cmake/Smoke.cmake also takes CONFIG_DIR, to run the same against another config directory
# The groups split by domain, never by count: a FAIL line names <Group>/<Case>, so a large group costs no time
# finding the failing case. They print nothing but failures, warnings and a summary; HUD_TEST_VERBOSE=1 and
# HUD_TEST_ONLY=<Group>[/<Case>] in the environment change that, see test/common.cmake.
enable_testing()
file(GLOB HUD_TEST_GROUPS LIST_DIRECTORIES true RELATIVE ${CMAKE_CURRENT_SOURCE_DIR}/test/cases CONFIGURE_DEPENDS
     ${CMAKE_CURRENT_SOURCE_DIR}/test/cases/*)
list(SORT HUD_TEST_GROUPS)
# Files right in test/cases are the defaults every group's cases fall back on.
file(GLOB HUD_TEST_SHARED LIST_DIRECTORIES false CONFIGURE_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/test/cases/*)
set(HUD_TEST_OUT ${CMAKE_CURRENT_BINARY_DIR}/test-output)
set(HUD_TEST_RUNS "")
# The vcs group runs as one test per case: each case sets up a repository with a dozen git processes, so the
# group would take longer than any other, and ctest -j could not spread it.
set(HUD_TEST_GROUPS_BY_CASE vcs)
foreach(group IN LISTS HUD_TEST_GROUPS)
  if(IS_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}/test/cases/${group})
    file(GLOB_RECURSE inputs CONFIGURE_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/test/cases/${group}/*)
    set(deps claude-hud-c-test claude-hud-c-runner fake-jj hud-bytes ${HUD_TEST_SHARED} ${inputs})
    if(group IN_LIST HUD_TEST_GROUPS_BY_CASE)
      file(GLOB entries LIST_DIRECTORIES true RELATIVE ${CMAKE_CURRENT_SOURCE_DIR}/test/cases/${group} CONFIGURE_DEPENDS
           ${CMAKE_CURRENT_SOURCE_DIR}/test/cases/${group}/*)
      set(cases "")
      foreach(e IN LISTS entries)
        if(IS_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}/test/cases/${group}/${e})
          list(APPEND cases ${e})
        endif()
      endforeach()
      list(SORT cases)
      list(JOIN cases "," all)
      foreach(c IN LISTS cases)
        list(APPEND HUD_TEST_RUNS ${group}-${c})
        set(HUD_TEST_SCRIPT_${group}-${c} test/run.cmake)
        set(HUD_TEST_ARGS_${group}-${c} -DGROUP=${group} -DSECTION=${c} -DSECTIONS=${all})
        set(HUD_TEST_DEPS_${group}-${c} ${deps})
      endforeach()
    else()
      list(APPEND HUD_TEST_RUNS ${group})
      set(HUD_TEST_SCRIPT_${group} test/run.cmake)
      set(HUD_TEST_DEPS_${group} ${deps})
    endif()
  endif()
endforeach()
# The cache group runs as one test per section: as a whole it takes as long as all other groups together,
# and ctest -j could not spread it.
set(HUD_CACHE_SECTIONS compact lf crlf cr ls ps mixed invalidate replaced same-name unsupported timeless claude-json)
list(JOIN HUD_CACHE_SECTIONS "," sections)
foreach(s IN LISTS HUD_CACHE_SECTIONS)
  list(APPEND HUD_TEST_RUNS cache-${s})
  set(HUD_TEST_SCRIPT_cache-${s} test/cache.cmake)
  set(HUD_TEST_ARGS_cache-${s} -DGROUP=cache -DSECTION=${s} -DSECTIONS=${sections})
  set(HUD_TEST_DEPS_cache-${s} claude-hud-c-test ${HUD_NOSTATE_TARGET} claude-hud-c-runner hud-bytes
      test/cache/lines.jsonl test/cache/config.json)
endforeach()
list(APPEND HUD_TEST_RUNS smoke)
set(HUD_TEST_SCRIPT_smoke cmake/Smoke.cmake)
set(HUD_TEST_DEPS_smoke claude-hud-c claude-hud-c-test ${HUD_NOSTATE_TARGET} claude-hud-c-runner hud-bytes)

# HUD_TEST_AFTER_BUILD: every build also runs the tests whose inputs changed, and fails when one fails. Each
# test leaves a stamp once all its checks passed; one that failed, or ran filtered by HUD_TEST_ONLY, leaves
# none and runs again on the next build. Off, the tests run only through ctest.
option(HUD_TEST_AFTER_BUILD "Run the tests as part of every build" ON)
set(HUD_TEST_STAMPS "")
set(HUD_TEST_NAMES "")
foreach(name IN LISTS HUD_TEST_RUNS)
  set(script ${HUD_TEST_SCRIPT_${name}})
  if(NOT DEFINED HUD_TEST_ARGS_${name})
    set(HUD_TEST_ARGS_${name} -DGROUP=${name})
  endif()
  set(command ${CMAKE_COMMAND} ${HUD_TEST_ARGS_${name}} -DBIN=${CMAKE_CURRENT_BINARY_DIR}
      -DRESULT=${HUD_TEST_OUT}/${name}.result)
  add_test(NAME ${name} COMMAND ${command} -P ${CMAKE_CURRENT_SOURCE_DIR}/${script})
  if(HUD_TEST_AFTER_BUILD)
    set(stamp ${HUD_TEST_OUT}/${name}.stamp)
    add_custom_command(OUTPUT ${stamp}
      COMMAND ${command} -DSTAMP=${stamp} -P ${CMAKE_CURRENT_SOURCE_DIR}/${script}
      DEPENDS ${HUD_TEST_DEPS_${name}} ${script} test/common.cmake
      COMMENT "Testing ${name}" VERBATIM)
    list(APPEND HUD_TEST_STAMPS ${stamp})
    list(APPEND HUD_TEST_NAMES ${name})
  endif()
endforeach()
if(HUD_TEST_AFTER_BUILD)
  list(JOIN HUD_TEST_NAMES "," names)
  add_custom_command(OUTPUT ${HUD_TEST_OUT}/summary.stamp
    COMMAND ${CMAKE_COMMAND} -DOUT=${HUD_TEST_OUT} -DGROUPS=${names} -DSTAMP=${HUD_TEST_OUT}/summary.stamp
            -P ${CMAKE_CURRENT_SOURCE_DIR}/test/summary.cmake
    DEPENDS ${HUD_TEST_STAMPS} test/summary.cmake COMMENT "Test summary" VERBATIM)
  add_custom_target(hud-tests ALL DEPENDS ${HUD_TEST_OUT}/summary.stamp)
endif()
