# Fails unless the writable globals and statics of the runner's sources (test/runner.c) are exactly those
# test/runner-statics.txt lists, each with what puts it back between two refreshes in one process: one it
# does not list would carry a refresh's leftovers into the next, which a process of its own never sees.
# Tables of constant pointers must not show up: on ELF the objects are compiled without position-independent
# code, which keeps them read-only; Mach-O puts them in a section of their own, which is not read here. Usage:
#   cmake -DNM=<LlvmNm> -DOBJECTS=<Object>,... -DLIST=<File> -DPLATFORM=posix|win32 [-DSTAMP=<File>]
#         -P CheckRunnerStatics.cmake
foreach(v NM OBJECTS LIST PLATFORM)
  if(NOT DEFINED ${v})
    message(FATAL_ERROR "CheckRunnerStatics.cmake: pass -D${v}=...")
  endif()
endforeach()
string(REPLACE "," ";" objects "${OBJECTS}")
# The darwin format names a Mach-O symbol's section, which its letter does not tell from read-only data;
# for other formats it is the usual one.
execute_process(COMMAND ${NM} --format=darwin ${objects} OUTPUT_VARIABLE out RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "llvm-nm exited with ${rc}")
endif()
string(REPLACE "\n" ";" lines "${out}")
set(found "")
foreach(line IN LISTS lines)
  # Mach-O prefixes C names with an underscore.
  if(line MATCHES "^[0-9a-fA-F]* +[bBdD] +([^ ]+)$")
    list(APPEND found ${CMAKE_MATCH_1})
  elseif(line MATCHES "^[0-9a-fA-F]* +\\(__DATA,__(data|bss|common)\\) +[a-z-]+ +_([^ ]+)$")
    list(APPEND found ${CMAKE_MATCH_2})
  endif()
endforeach()
if(NOT found)
  message(FATAL_ERROR "no writable symbol read from the runner's objects, so the check proves nothing")
endif()
list(REMOVE_DUPLICATES found)

# <Name> <What resets it> [posix|win32 when only one platform has it]
file(STRINGS ${LIST} entries REGEX "^[^#]")
set(listed "")
foreach(e IN LISTS entries)
  if(e MATCHES "^([^ ]+) +[^ ]+( +(posix|win32))?$")
    # A group that took no part may be left unset, and if() would then compare the variable's name.
    set(only "${CMAKE_MATCH_3}")
    if(only STREQUAL "" OR only STREQUAL PLATFORM)
      list(APPEND listed ${CMAKE_MATCH_1})
    endif()
  elseif(NOT e STREQUAL "")
    message(FATAL_ERROR "${LIST}: not <Name> <Reset> [posix|win32]: ${e}")
  endif()
endforeach()
set(new ${found})
list(REMOVE_ITEM new ${listed})
set(gone ${listed})
list(REMOVE_ITEM gone ${found})
if(new OR gone)
  set(m "")
  foreach(n IN LISTS new)
    string(APPEND m "\n  ${n}: not in ${LIST}; reset it in runner_reset (test/runner.c) and list it")
  endforeach()
  foreach(n IN LISTS gone)
    string(APPEND m "\n  ${n}: listed in ${LIST} but no longer in the sources")
  endforeach()
  message(FATAL_ERROR "the runner's writable globals and statics differ from the list:${m}")
endif()
if(DEFINED STAMP)
  file(TOUCH ${STAMP})
endif()
