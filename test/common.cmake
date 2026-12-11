# Shared by the test drivers (run.cmake, cache.cmake): the report, the environment a refresh runs in,
# the placeholders of the case files, and the canonical form outputs are compared in.
#
# The report is quiet: a check that passes prints nothing, a failing one prints one FAIL line naming
# <Group>/<Case> and where it differs, and the group prints its summary only when something failed
# or warned. Three switches, read from the environment so that ctest, a build that runs the tests and
# CI all take them alike; the program under test reads none:
#   HUD_TEST_VERBOSE=1                 also print a PASS line per check and the summary
#   HUD_TEST_ONLY=<Group>[/<Case>],..  run only these; a filtered run never marks its group done
#   HUD_TEST_PROCESS=1                 each refresh as a process of its own (see "refreshes" below)
#
# Defined by the caller: GROUP, BIN (the build directory), optionally STAMP (written once every check
# of the group passed, so a build reruns only what changed) and RESULT (the counts, for the summary).
# A group that ctest runs in parts, so that ctest -j spreads it, also gets SECTION, the one case this run
# is for, and SECTIONS, all those the parts cover, comma-separated.
foreach(v GROUP BIN)
  if(NOT DEFINED ${v})
    message(FATAL_ERROR "${CMAKE_CURRENT_LIST_FILE}: pass -D${v}=...")
  endif()
endforeach()
if(CMAKE_HOST_WIN32)
  set(HUD_EXE_SUFFIX .exe)
  set(HUD_PATH_SEP ";")
else()
  set(HUD_EXE_SUFFIX "")
  set(HUD_PATH_SEP ":")
endif()
set(HUD_TEST_DIR ${CMAKE_CURRENT_LIST_DIR})
set(HUD_OUT ${BIN}/test-output)
# A fresh work directory per run: nothing a run leaves behind is deleted, and nothing left from an
# earlier run can leak into this one. Old runs stay in the build directory until it goes.
string(TIMESTAMP _stamp "%Y%m%d-%H%M%S")
string(RANDOM LENGTH 6 ALPHABET 0123456789abcdef _rnd)
set(HUD_RUN_ID run-${_stamp}-${_rnd})
set(HUD_RUN ${BIN}/test-work/${HUD_RUN_ID})
# The frozen clock and memory figures of the test build (HUD_C_TEST): noon UTC, so that every time
# zone from UTC-11 to UTC+11 sees the same date.
set(HUD_NOW_MS 1791633600000)
set(HUD_MEM 17179869184:5368709120)

# ---- report ----

set(HUD_VERBOSE FALSE)
if("$ENV{HUD_TEST_VERBOSE}" MATCHES "^(1|[Tt][Rr][Uu][Ee]|[Oo][Nn]|[Yy][Ee][Ss])$")
  set(HUD_VERBOSE TRUE)
endif()
set(HUD_FILTERED FALSE)
if(NOT "$ENV{HUD_TEST_ONLY}" STREQUAL "")
  set(HUD_FILTERED TRUE)
endif()
set(HUD_BY_PROCESS FALSE)
if("$ENV{HUD_TEST_PROCESS}" MATCHES "^(1|[Tt][Rr][Uu][Ee]|[Oo][Nn]|[Yy][Ee][Ss])$" OR DEFINED REFERENCE)
  set(HUD_BY_PROCESS TRUE)
endif()
set_property(GLOBAL PROPERTY hud_passed 0)
set_property(GLOBAL PROPERTY hud_failed 0)
set_property(GLOBAL PROPERTY hud_skipped 0)
set_property(GLOBAL PROPERTY hud_warned 0)

set(HUD_ONLY "")
if(HUD_FILTERED)
  string(REPLACE "," ";" _only "$ENV{HUD_TEST_ONLY}")
  foreach(_o IN LISTS _only)
    string(STRIP "${_o}" _o)
    if(NOT _o STREQUAL "")
      list(APPEND HUD_ONLY "${_o}")
    endif()
  endforeach()
endif()

# Whether <Case> of this group is to run under HUD_TEST_ONLY. The entries that matched are kept, so
# that hud_finish can report one that matched nothing.
function(hud_selected case out)
  set_property(GLOBAL APPEND PROPERTY hud_cases_seen "${case}")
  if(DEFINED SECTION AND NOT case STREQUAL SECTION)
    set(${out} FALSE PARENT_SCOPE)
    return()
  endif()
  set(sel TRUE)
  if(HUD_FILTERED)
    set(sel FALSE)
    foreach(o IN LISTS HUD_ONLY)
      if(o STREQUAL GROUP OR o STREQUAL "${GROUP}/${case}")
        set(sel TRUE)
        set_property(GLOBAL APPEND PROPERTY hud_only_hit "${o}")
      endif()
    endforeach()
  endif()
  set(${out} ${sel} PARENT_SCOPE)
endfunction()

# A failure of the run as a whole rather than of one case.
function(hud_fail_group what)
  hud_count(failed)
  message("FAIL ${GROUP}: ${what}")
endfunction()

# Every group a HUD_TEST_ONLY entry may name: the directories under test/cases, and the two groups
# with drivers of their own (CMakeLists.txt).
function(hud_known_groups out)
  file(GLOB dirs LIST_DIRECTORIES true RELATIVE ${HUD_TEST_DIR}/cases ${HUD_TEST_DIR}/cases/*)
  set(groups cache smoke)
  foreach(d IN LISTS dirs)
    if(IS_DIRECTORY ${HUD_TEST_DIR}/cases/${d})
      list(APPEND groups ${d})
    endif()
  endforeach()
  set(${out} "${groups}" PARENT_SCOPE)
endfunction()

# A run in which nothing ran is not a pass: an empty group, a group whose every case was skipped,
# and a HUD_TEST_ONLY entry that selects nothing would otherwise all pass in silence. Each group
# checks the entries that name it; an entry naming no group at all fails in every group, since
# which groups run (ctest -R, a build) is not known here.
function(hud_check_ran)
  get_property(passed GLOBAL PROPERTY hud_passed)
  get_property(failed GLOBAL PROPERTY hud_failed)
  get_property(skipped GLOBAL PROPERTY hud_skipped)
  math(EXPR total "${passed} + ${failed}")
  if(DEFINED SECTION)
    string(REPLACE "," ";" parts "${SECTIONS}")
    get_property(seen GLOBAL PROPERTY hud_cases_seen)
    foreach(c IN LISTS seen)
      if(NOT c IN_LIST parts)
        hud_fail_group("${c} is run by no part of the group: "
                       "configure again, or add it to the parts CMakeLists.txt lists")
      endif()
    endforeach()
  endif()
  if(HUD_FILTERED)
    get_property(hit GLOBAL PROPERTY hud_only_hit)
    hud_known_groups(known)
    foreach(o IN LISTS HUD_ONLY)
      string(REGEX REPLACE "/.*" "" g "${o}")
      if(NOT g IN_LIST known)
        hud_fail_group("HUD_TEST_ONLY entry ${o} names no group (groups: ${known})")
      elseif(g STREQUAL GROUP AND NOT o IN_LIST hit)
        set(c "")
        if(o MATCHES "/(.*)$")
          set(c "${CMAKE_MATCH_1}")
        endif()
        # In a run for one part, an entry for another part is that part's to report.
        if(NOT (DEFINED SECTION AND c IN_LIST parts AND NOT c STREQUAL SECTION))
          hud_fail_group("HUD_TEST_ONLY entry ${o} matches no case")
        endif()
      endif()
    endforeach()
    if(total EQUAL 0 AND skipped GREATER 0)
      hud_fail_group("every selected case was skipped; nothing was checked")
    endif()
  elseif(total EQUAL 0)
    if(skipped GREATER 0)
      hud_fail_group("every case was skipped; nothing was checked")
    else()
      hud_fail_group("no case ran")
    endif()
  endif()
endfunction()

function(hud_count what)
  get_property(n GLOBAL PROPERTY hud_${what})
  math(EXPR n "${n} + 1")
  set_property(GLOBAL PROPERTY hud_${what} ${n})
endfunction()

function(hud_pass case)
  hud_count(passed)
  if(HUD_VERBOSE)
    message("PASS ${GROUP}/${case}")
  endif()
endfunction()

# <What> names the failure; an optional third argument holds detail lines, already indented (output
# may hold semicolons, so the details are one string, not a list).
function(hud_fail case what)
  hud_count(failed)
  set(detail "")
  if(ARGC GREATER 2)
    set(detail "${ARGV2}")
  endif()
  message("FAIL ${GROUP}/${case}: ${what}${detail}")
endfunction()

function(hud_warn what)
  hud_count(warned)
  message("WARN ${GROUP}: ${what}")
endfunction()

# A check that cannot run here, for a reason outside the program (such as a system locale it does not
# reproduce). Counted apart and warned about once per reason.
function(hud_skip case why)
  hud_count(skipped)
  get_property(seen GLOBAL PROPERTY hud_skip_reasons)
  if(NOT why IN_LIST seen)
    set_property(GLOBAL APPEND PROPERTY hud_skip_reasons "${why}")
    hud_warn("${why}; such checks are skipped")
  endif()
  if(HUD_VERBOSE)
    message("SKIP ${GROUP}/${case}: ${why}")
  endif()
endfunction()

# Ends the group: the summary when it is of interest, the counts for the build's summary, the stamp
# when the whole group passed, and a failing exit code when anything failed. A filtered run that ran
# anything here prints its line too: no build summary follows it, as it leaves no stamp.
function(hud_finish)
  hud_env_check()
  hud_check_ran()
  foreach(k passed failed skipped warned)
    get_property(${k} GLOBAL PROPERTY hud_${k})
  endforeach()
  math(EXPR total "${passed} + ${failed}")
  set(line "${GROUP}: ${passed}/${total} passed")
  if(skipped)
    string(APPEND line ", ${skipped} skipped")
  endif()
  if(DEFINED RESULT AND NOT HUD_FILTERED)
    file(WRITE ${RESULT} "${GROUP} ${passed} ${total} ${skipped}\n")
  endif()
  if(failed)
    if(CMAKE_VERSION VERSION_GREATER_EQUAL 3.29)
      message("${line}")
      cmake_language(EXIT 1)
    endif()
    message(FATAL_ERROR "${line}")
  endif()
  math(EXPR ran "${total} + ${skipped}")
  if(warned OR HUD_VERBOSE OR (HUD_FILTERED AND ran GREATER 0))
    message("${line}")
  endif()
  if(DEFINED STAMP AND NOT HUD_FILTERED)
    file(TOUCH ${STAMP})
  endif()
endfunction()

# ---- environment ----

# Only these survive from the caller's environment. The program and upstream read variables
# (ANTHROPIC_BASE_URL, CLAUDE_CONFIG_DIR, COLUMNS, LANG, TZ and more) whose stray values change the
# output, so everything not needed to start a process goes, and each refresh gets what it needs.
set(HUD_ENV_KEEP PATH SYSTEMROOT SYSTEMDRIVE WINDIR COMSPEC PATHEXT TEMP TMP TMPDIR)
set(HUD_PATH0 "$ENV{PATH}")

# How long any one process a test starts may run, in seconds. A refresh or a git call takes milliseconds; one
# still running after this is hung, and execute_process ends it and reports a timeout as its result.
set(HUD_RUN_TIMEOUT 60)

# The names of the variables in the environment, the kept ones left out. Starts a process, so it runs
# at the start of a group and at its end (hud_env_check), not per refresh.
function(hud_env_names out)
  execute_process(COMMAND ${CMAKE_COMMAND} -E environment OUTPUT_VARIABLE all COMMAND_ERROR_IS_FATAL ANY)
  string(REGEX MATCHALL "(^|\n)[^=\n]+=" names "${all}")
  set(r "")
  foreach(n IN LISTS names)
    string(REGEX REPLACE "^\n?(.*)=$" "\\1" n "${n}")
    string(TOUPPER "${n}" upper)
    if(NOT upper IN_LIST HUD_ENV_KEEP)
      list(APPEND r "${n}")
    endif()
  endforeach()
  set(${out} "${r}" PARENT_SCOPE)
endfunction()
# The caller's variables go at once. What a process still lists after that, the system adds to every
# process it starts (macOS: __CF_USER_TEXT_ENCODING); the program gets it too, whatever the driver does.
hud_env_names(_names)
foreach(_n IN LISTS _names)
  unset(ENV{${_n}})
endforeach()
hud_env_names(HUD_ENV_ADDED)
# What the next hud_env_reset unsets: whatever was set through hud_setenv since the last one.
set_property(GLOBAL PROPERTY hud_env_set "")

# Sets a variable for the refreshes up to the next hud_env_reset, which unsets it. Every variable a
# driver or a case sets goes through here; one set otherwise would leak into the cases after it.
function(hud_setenv name value)
  set(ENV{${name}} "${value}")
  set_property(GLOBAL APPEND PROPERTY hud_env_set "${name}")
endfunction()

# Fails the group when a variable not kept is in the environment that hud_setenv did not set.
function(hud_env_check)
  hud_env_names(now)
  get_property(set GLOBAL PROPERTY hud_env_set)
  foreach(n IN LISTS now)
    if(NOT n IN_LIST set AND NOT n IN_LIST HUD_ENV_ADDED)
      hud_fail_group("${n} was set without hud_setenv, so a reset does not unset it")
    endif()
  endforeach()
endfunction()

# Unsets every variable not kept, then sets the ones every refresh gets for the work directory <Dir>.
function(hud_env_reset dir)
  get_property(names GLOBAL PROPERTY hud_env_set)
  foreach(n IN LISTS names)
    unset(ENV{${n}})
  endforeach()
  set_property(GLOBAL PROPERTY hud_env_set "")
  # GIT_CEILING_DIRECTORIES: a build directory inside a git checkout must not make the cwd a repository.
  foreach(pair "CLAUDE_CONFIG_DIR;${dir}/claude" "HOME;${dir}/home" "USERPROFILE;${dir}/home" "HUD_CACHE_DIR;${dir}/state"
               "GIT_CONFIG_GLOBAL;${dir}/home/.gitconfig" "GIT_CEILING_DIRECTORIES;${dir}")
    list(GET pair 0 k)
    list(GET pair 1 v)
    file(TO_NATIVE_PATH "${v}" v)
    hud_setenv(${k} "${v}")
  endforeach()
  hud_setenv(HUD_FAKE_NOW_MS ${HUD_NOW_MS})
  hud_setenv(HUD_FAKE_MEM ${HUD_MEM})
  hud_setenv(GIT_CONFIG_NOSYSTEM 1)
  file(TO_NATIVE_PATH "${BIN}/fake-jj" jj)
  set(ENV{PATH} "${jj}${HUD_PATH_SEP}${HUD_PATH0}")
  file(MAKE_DIRECTORY ${dir}/claude ${dir}/home ${dir}/proj)
  file(TOUCH ${dir}/home/.gitconfig)
endfunction()

# Sets <Out> to whether two files differ in any byte. file(SHA256) reads the bytes as they are, where
# file(READ) would drop what follows a NUL and, on Windows, turn \r\n into \n.
function(hud_files_differ a b out)
  file(SHA256 ${a} ha)
  file(SHA256 ${b} hb)
  if(ha STREQUAL hb)
    set(${out} FALSE PARENT_SCOPE)
  else()
    set(${out} TRUE PARENT_SCOPE)
  endif()
endfunction()

# ---- placeholders ----

# The placeholders for the work directory <Dir>, set in the caller: HUD_NATIVE_<Name> the native path,
# HUD_JSON_<Name> the same inside a JSON string, for WORK (the directory), PROJ (the cwd the stdin
# names), CLAUDE (CLAUDE_CONFIG_DIR), HOME, and HUD_URL_WORK the file URL of WORK as the program
# writes it into hyperlinks.
macro(hud_placeholders dir transcript)
  foreach(_p "WORK;${dir}" "PROJ;${dir}/proj" "CLAUDE;${dir}/claude" "HOME;${dir}/home" "TRANSCRIPT;${transcript}")
    list(GET _p 0 _k)
    list(GET _p 1 _v)
    file(TO_NATIVE_PATH "${_v}" HUD_NATIVE_${_k})
    string(REPLACE "\\" "\\\\" HUD_JSON_${_k} "${HUD_NATIVE_${_k}}")
  endforeach()
  file(TO_CMAKE_PATH "${dir}" HUD_SLASH_WORK)
  if(CMAKE_HOST_WIN32)
    set(HUD_JSON_SEP "\\\\")
  else()
    set(HUD_JSON_SEP "/")
  endif()
  hud_file_url("${dir}" HUD_URL_WORK)
endmacro()

# node's pathToFileURL: forward slashes, a leading / before a drive letter, and percent-encoding of the
# bytes a URL path may not hold as they are.
function(hud_file_url path out)
  # A semicolon would be kept too, but cannot pass through a CMake list; it is encoded here, and the
  # leftover check in hud_canon then reports the mismatch instead of a wrong comparison.
  set(keep "^[A-Za-z0-9._~!$&'()*+,=:@/[|^-]*$")
  string(REPLACE "]" "" rest "${path}")
  if(rest MATCHES "${keep}")
    set(url "${path}")
  else()
    string(LENGTH "${path}" n)
    set(url "")
    math(EXPR last "${n} - 1")
    foreach(i RANGE 0 ${last})
      string(SUBSTRING "${path}" ${i} 1 c)
      if(c MATCHES "${keep}" OR c STREQUAL "]")
        string(APPEND url "${c}")
      else()
        string(HEX "${c}" h)
        string(TOUPPER "${h}" h)
        string(APPEND url "%${h}")
      endif()
    endforeach()
  endif()
  if(CMAKE_HOST_WIN32)
    set(url "/${url}")
  endif()
  set(${out} "file://${url}" PARENT_SCOPE)
endfunction()

# Values set in the environment of a refresh (env.txt): @REP:<N>:<Text>@ and @x<hh>@ as in case files,
# see hud_copy_subst; the path placeholders do not apply. Needs hud_placeholders in the caller's scope.
function(hud_subst text out)
  while(text MATCHES "@REP:([0-9]+):([^@]*)@")
    string(REPEAT "${CMAKE_MATCH_2}" ${CMAKE_MATCH_1} r)
    string(REPLACE "${CMAKE_MATCH_0}" "${r}" text "${text}")
  endwhile()
  while(text MATCHES "@x([0-9a-f][0-9a-f])@")
    set(m "${CMAKE_MATCH_0}")
    math(EXPR b "0x${CMAKE_MATCH_1}")
    if(b EQUAL 0)
      message(FATAL_ERROR "@x00@: a NUL byte cannot be passed in the environment")
    endif()
    string(ASCII ${b} c)
    string(REPLACE "${m}" "${c}" text "${text}")
  endwhile()
  set(${out} "${text}" PARENT_SCOPE)
endfunction()

set(HUD_BYTES ${BIN}/test-tools/bytes${HUD_EXE_SUFFIX})
set(HUD_RUNNER ${BIN}/claude-hud-c-runner${HUD_EXE_SUFFIX})
set(HUD_BUILD_state ${BIN}/claude-hud-c-test${HUD_EXE_SUFFIX})
set(HUD_BUILD_nostate ${BIN}/claude-hud-c-test-nostate${HUD_EXE_SUFFIX})
foreach(exe ${HUD_BYTES} ${HUD_RUNNER} ${HUD_BUILD_state})
  if(NOT EXISTS ${exe})
    message(FATAL_ERROR "${CMAKE_CURRENT_LIST_FILE}: missing ${exe}; build first")
  endif()
endforeach()

# ---- refreshes ----

# A driver queues the refreshes and the file changes between them (test/runner.c names them), then runs
# them with hud_ops_run and checks what they left. By default the runner does them all in one process:
# starting a process costs milliseconds, many times more under emulation or a virus scanner, so a
# process per refresh would make the tests' time mostly a measure of the machine. With
# HUD_TEST_PROCESS=1, and when writing the expected files from upstream, each runs at once as it is
# queued, a refresh as a process of the test build (or the one without parse state) of its own, as the
# program runs for real. Both modes check the same results, so CI running both shows the runner hides
# nothing.
set_property(GLOBAL PROPERTY hud_ops "")

# Runs the runner's operations in <Text>, one argument per line (see hud_bytes_queue for why not as a
# list). A group's refreshes take seconds; the limit ends a hung one below the 300 s CI gives ctest, so
# that the message, not ctest, says which refresh the runner stopped at: the first that left no exit code.
function(hud_runner_run text)
  file(WRITE ${HUD_RUN}/runner-ops.txt "${text}")
  execute_process(COMMAND ${HUD_RUNNER} ${HUD_RUN}/runner-ops.txt RESULT_VARIABLE code ERROR_VARIABLE err
                  TIMEOUT 240)
  if(code EQUAL 0)
    return()
  endif()
  set(at "none")
  set(rest "+\n${text}")
  while(at STREQUAL "none")
    string(FIND "${rest}" "+\nrefresh\n" i)
    if(i EQUAL -1)
      break()
    endif()
    math(EXPR i "${i} + 10")
    string(SUBSTRING "${rest}" ${i} -1 rest)
    # <Build> <Cwd> <Stdin> <Out> <Err> <Code>, one per line
    string(REGEX MATCH "^[^\n]*\n([^\n]*)\n[^\n]*\n([^\n]*)\n[^\n]*\n([^\n]*)\n" _ "${rest}")
    if(NOT EXISTS "${CMAKE_MATCH_3}")
      set(at "the refresh in ${CMAKE_MATCH_1} writing ${CMAKE_MATCH_2}")
    endif()
  endwhile()
  message(FATAL_ERROR "runner exited ${code} at ${at}: ${err}")
endfunction()

# Queues a file change of the runner: the operation's name and arguments, none holding a semicolon.
function(hud_op)
  set(lines "")
  foreach(a IN LISTS ARGN)
    string(APPEND lines "${a}\n")
  endforeach()
  if(HUD_BY_PROCESS)
    hud_runner_run("${lines}")
  else()
    set_property(GLOBAL APPEND_STRING PROPERTY hud_ops "+\n${lines}")
  endif()
endfunction()

# Queues a refresh by <Build> (state, or nostate for the build without the saved parse state) in <Cwd>,
# reading <Stdin>; it leaves <Out>.out, <Out>.err and <Out>.code, the exit code. Its environment is the
# driver's as it is now: the variables kept and those set through hud_setenv. What the system adds to every
# process it starts (HUD_ENV_ADDED) a process of its own has and the runner's refresh has not; the program
# reads none of it.
function(hud_queue_refresh build cwd stdin out)
  if(HUD_BY_PROCESS)
    if(NOT EXISTS ${HUD_BUILD_${build}})
      message(FATAL_ERROR "${CMAKE_CURRENT_FUNCTION}: missing ${HUD_BUILD_${build}}; build first, the one without "
                          "parse state configured with -DHUD_TEST_NOSTATE=ON")
    endif()
    execute_process(COMMAND ${HUD_BUILD_${build}} INPUT_FILE ${stdin} OUTPUT_FILE ${out}.out ERROR_FILE ${out}.err
                    RESULT_VARIABLE code WORKING_DIRECTORY ${cwd} TIMEOUT ${HUD_RUN_TIMEOUT})
    file(WRITE ${out}.code "${code}")
    return()
  endif()
  # A native cwd, as a process started there gets: the program shows it.
  file(TO_NATIVE_PATH "${cwd}" cwd)
  set(lines "+\nrefresh\n${build}\n${cwd}\n${stdin}\n${out}.out\n${out}.err\n${out}.code\n")
  get_property(names GLOBAL PROPERTY hud_env_set)
  list(APPEND names ${HUD_ENV_KEEP})
  list(REMOVE_DUPLICATES names)
  foreach(n IN LISTS names)
    if(DEFINED ENV{${n}})
      string(APPEND lines "${n}=$ENV{${n}}\n")
    endif()
  endforeach()
  set_property(GLOBAL APPEND_STRING PROPERTY hud_ops "${lines}")
endfunction()

# Runs what was queued.
function(hud_ops_run)
  get_property(q GLOBAL PROPERTY hud_ops)
  if(NOT q STREQUAL "")
    set_property(GLOBAL PROPERTY hud_ops "")
    string(SUBSTRING "${q}" 2 -1 q)
    hud_runner_run("${q}")
  endif()
endfunction()

# Operations for one bytes process, run in the order queued by hud_bytes_flush: a process per operation
# would cost a case several process starts where one does. They go to bytes through a file, one argument
# per line (test/bytes.c: @<File>): in a CMake list a value ending in a backslash, such as the path
# separator on Windows, would swallow the separator after it.
set_property(GLOBAL PROPERTY hud_bytes_queue "")
set_property(GLOBAL PROPERTY hud_canon_queue "")
function(hud_bytes_queue)
  set(lines "+\n")
  foreach(a IN LISTS ARGN)
    string(APPEND lines "${a}\n")
  endforeach()
  set_property(GLOBAL APPEND_STRING PROPERTY hud_bytes_queue "${lines}")
endfunction()

# Runs the queued operations and sets <Out> to what they printed.
function(hud_bytes_flush out)
  get_property(q GLOBAL PROPERTY hud_bytes_queue)
  set(o "")
  if(NOT q STREQUAL "")
    string(SUBSTRING "${q}" 2 -1 q)
    set_property(GLOBAL PROPERTY hud_bytes_queue "")
    file(WRITE ${HUD_RUN}/bytes-args.txt "${q}")
    execute_process(COMMAND ${HUD_BYTES} @${HUD_RUN}/bytes-args.txt OUTPUT_VARIABLE o COMMAND_ERROR_IS_FATAL ANY)
  endif()
  set(${out} "${o}" PARENT_SCOPE)
endfunction()

# Queues writing a case file into the work directory, byte for byte (test/bytes.c: subst), <Count> times
# if given: a carriage return a checkout may have added is dropped (case files hold none of their own),
# then
#   @REP:<N>:<Text>@   <Text> (no @ in it) N times
#   @WORK@ @PROJ@ @CLAUDE@ @HOME@ @TRANSCRIPT@   the paths, escaped for a JSON string
#   @SEP@              the path separator, escaped likewise
#   @x<hh>@            the byte <hh> in lowercase hex, 01 to ff: a carriage return is @x0d@
# Needs hud_placeholders in the caller's scope.
function(hud_queue_subst src dst)
  set(count 1)
  if(ARGC GREATER 2)
    set(count ${ARGV2})
  endif()
  get_filename_component(d "${dst}" DIRECTORY)
  file(MAKE_DIRECTORY "${d}")
  set(values "")
  foreach(p WORK PROJ CLAUDE HOME TRANSCRIPT SEP)
    list(APPEND values "${p}=${HUD_JSON_${p}}")
  endforeach()
  hud_bytes_queue(subst ${src} ${dst} ${count} ${values})
endfunction()

# The same, written before it returns, together with whatever else was queued.
function(hud_copy_subst src dst)
  set(count 1)
  if(ARGC GREATER 2)
    set(count ${ARGV2})
  endif()
  hud_queue_subst(${src} ${dst} ${count})
  hud_bytes_flush(_)
endfunction()

# ---- canonical form ----

# Queues writing the canonical form of an output file to <Dst>, the form expected files hold: every
# carriage return as @x0d@ (so a checkout that converts line ends cannot touch it) and the work directory
# as @WORKURL@ (its file URL) or @WORK@, the latter also where it is written with forward slashes: on
# Windows upstream joins the cwd's segments with / for pathLevels full, so @WORK@/proj stands on every
# platform and one expected file holds. hud_canon_flush keeps why one has none under <Key>, naming the
# output by <Label>. Needs hud_placeholders in the caller's scope.
function(hud_queue_canon src dst label key)
  get_filename_component(d "${dst}" DIRECTORY)
  file(MAKE_DIRECTORY "${d}")
  # canon writes nothing for a source holding a NUL, so a <Dst> left from an earlier step must not stand.
  file(REMOVE "${dst}")
  hud_bytes_queue(canon ${src} ${dst} "WORKURL=${HUD_URL_WORK}" "WORK=${HUD_JSON_WORK}" "WORK=${HUD_NATIVE_WORK}"
                  "WORK=${HUD_SLASH_WORK}")
  string(SHA256 key "${key}")
  set_property(GLOBAL PROPERTY hud_canon_problem_${key} "")
  set_property(GLOBAL APPEND PROPERTY hud_canon_queue "${key}|${label}|${dst}")
endfunction()

# Writes what was queued, keeping for each key why the last of its outputs that has no canonical form has
# none, after its label: it holds a NUL, which the form cannot carry, or the work directory in a form not
# replaced.
function(hud_canon_flush)
  hud_bytes_flush(o)
  get_property(q GLOBAL PROPERTY hud_canon_queue)
  set_property(GLOBAL PROPERTY hud_canon_queue "")
  foreach(e IN LISTS q)
    string(REGEX MATCH "^([^|]*)\\|([^|]*)\\|(.*)$" _ "${e}")
    set(key "${CMAKE_MATCH_1}")
    set(label "${CMAKE_MATCH_2}")
    set(dst "${CMAKE_MATCH_3}")
    set(p "")
    if(NOT EXISTS "${dst}")
      if(NOT o MATCHES "(^|\n)nul ")
        message(FATAL_ERROR "bytes canon wrote no ${dst} and reported no NUL byte")
      endif()
      set(p "holds a NUL byte")
    else()
      file(READ "${dst}" t)
      string(FIND "${t}" "${HUD_RUN_ID}" at)
      if(at GREATER -1)
        set(p "holds the work directory in a form the driver does not replace")
      endif()
    endif()
    if(p AND label)
      set_property(GLOBAL PROPERTY hud_canon_problem_${key} "${label} ${p}")
    elseif(p)
      set_property(GLOBAL PROPERTY hud_canon_problem_${key} "${p}")
    endif()
  endforeach()
endfunction()

# Sets <Out> to what hud_canon_flush kept under <Key>.
function(hud_canon_problem key out)
  string(SHA256 key "${key}")
  get_property(p GLOBAL PROPERTY hud_canon_problem_${key})
  set(${out} "${p}" PARENT_SCOPE)
endfunction()

# Writes the canonical form of one output file at once; see hud_queue_canon.
function(hud_canon src dst problem)
  hud_queue_canon(${src} ${dst} "" ${dst})
  hud_canon_flush()
  hud_canon_problem(${dst} p)
  set(${problem} "${p}" PARENT_SCOPE)
endfunction()

# Shows a byte string on one line: escape as \e, tab as \t, newline as \n.
function(hud_visible s out)
  string(ASCII 27 esc)
  string(REPLACE "${esc}" "\\e" s "${s}")
  string(REPLACE "\t" "\\t" s "${s}")
  string(REPLACE "\n" "\\n" s "${s}")
  set(${out} "${s}" PARENT_SCOPE)
endfunction()

# A window of up to <Len> bytes of <S> from <From>, widened to whole UTF-8 characters.
function(hud_window s from len out)
  string(LENGTH "${s}" n)
  if(from GREATER n)
    set(from ${n})
  endif()
  math(EXPR to "${from} + ${len}")
  if(to GREATER n)
    set(to ${n})
  endif()
  foreach(edge from to)
    while(${edge} GREATER 0 AND ${edge} LESS n)
      string(SUBSTRING "${s}" ${${edge}} 1 c)
      string(HEX "${c}" h)
      if(NOT h MATCHES "^[89ab]")
        break()
      endif()
      math(EXPR ${edge} "${${edge}} - 1")
    endwhile()
  endforeach()
  math(EXPR k "${to} - ${from}")
  string(SUBSTRING "${s}" ${from} ${k} w)
  set(${out} "${w}" PARENT_SCOPE)
endfunction()

# The line of <S> from byte <From> on, at most a window, shown visibly.
function(hud_diff_line s from out)
  hud_window("${s}" ${from} 120 w)
  string(FIND "${w}" "\n" cut)
  if(cut GREATER -1)
    math(EXPR cut "${cut} + 1")
    string(SUBSTRING "${w}" 0 ${cut} w)
  endif()
  if(w STREQUAL "")
    set(w "(end)")
  endif()
  hud_visible("${w}" w)
  set(${out} "${w}" PARENT_SCOPE)
endfunction()

# Where <A> (expected) and <B> (actual) first differ, as the detail string for hud_fail: the line and
# byte, and both sides from shortly before that point to the end of the line.
function(hud_first_diff a b out)
  string(LENGTH "${a}" la)
  string(LENGTH "${b}" lb)
  set(lo 0)
  set(hi ${la})
  if(lb LESS la)
    set(hi ${lb})
  endif()
  while(lo LESS hi)
    math(EXPR mid "(${lo} + ${hi} + 1) / 2")
    string(SUBSTRING "${a}" 0 ${mid} pa)
    string(SUBSTRING "${b}" 0 ${mid} pb)
    if(pa STREQUAL pb)
      set(lo ${mid})
    else()
      math(EXPR hi "${mid} - 1")
    endif()
  endwhile()
  string(SUBSTRING "${a}" 0 ${lo} pre)
  string(REGEX MATCHALL "\n" nl "${pre}")
  list(LENGTH nl line)
  math(EXPR line "${line} + 1")
  string(FIND "${pre}" "\n" start REVERSE)
  math(EXPR start "${start} + 1")
  math(EXPR col "${lo} - ${start} + 1")
  set(from ${start})
  if(col GREATER 50)
    math(EXPR from "${lo} - 40")
  endif()
  hud_diff_line("${a}" ${from} wa)
  hud_diff_line("${b}" ${from} wb)
  set(${out} " at line ${line}, byte ${col}\n     expected ${wa}\n     actual   ${wb}" PARENT_SCOPE)
endfunction()
