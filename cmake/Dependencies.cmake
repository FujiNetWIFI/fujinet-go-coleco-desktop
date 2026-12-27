# External source dependencies.
#
# Standard practice for every target in the FujiNet Go family: the build
# provides each dependency for itself. A plain `git clone` of this repository
# (no --recurse-submodules), GNOME Builder, a flatpak build or a source
# tarball all end up with a usable checkout without the developer having to
# know the dependency exists.
#
# Two dependencies:
#
#   adamcore          the clean-room Coleco ADAM / ColecoVision emulator core
#                     (GPL-3.0-or-later). Staged into core/adamcore-generated
#                     by cmake/StageAdamcore.cmake and compiled as if it were
#                     ours, the same arrangement fujinet-go-adam-desktop uses.
#
#   fujinet-firmware  The ColecoVision cart protocol (pico/coleco and
#                     pico/common -- the mailbox spec in fuji_mailbox.h, the
#                     shared fujibus/fujimail/fuji_cfg/colmap sources, the
#                     baked CONFIG, and the MAME cart device
#                     core/coleco/fujinet_cart.c is transposed from). The pin
#                     is on the tschak909 fork until its two commits merge.
#
# Resolution order:
#   1. ADAMCORE_SRC / FUJINET_SRC (cache variable or environment) -- an
#      out-of-tree working checkout, which is how these are developed in
#      tandem, e.g.
#          cmake -B build -DADAMCORE_SRC=~/Workspace/adamcore \
#                         -DFUJINET_SRC=~/Workspace/fujinet-firmware
#   2. third_party/<name>, initialising the submodule when this tree is a git
#      checkout.
#   3. No git metadata to work from (release tarballs, some IDE source
#      copies): a direct clone of the pinned commit.

find_package(Git QUIET)

# adamcore, main (d4984a1). Carries the ColecoVision half this app needs:
# the cartridge-device vtable (adamcore_cart_ops) the FujiNet mailbox plugs
# into, the Opcode Super Game Module, the corrected stock-console memory map,
# and adamcore-sources.cmake (tschak909/adamcore#1, #2), and the debugger hooks:
# the Z80 bus hook and beam (#4), per-line VDP register capture, an SN76489
# register mirror and read-only state accessors (#7). Since #13 the Z80 has the
# console's wait state in every M1 cycle.
set(ADAMCORE_COMMIT "d4984a17b049067c9195f38f7a5631ccb6f6bee1")
set(ADAMCORE_URL "https://github.com/tschak909/adamcore")

# fujinet-firmware master (a60742caf). Carries the baked assembly CONFIG
# (#2288), the BoIP idle-wait fix (#2247), .rom/.bin carts (#2443) and APPBANK
# (#2286), the mapper that serves M.U.L.E.'s 56K image (32K client plus 8K
# pages); without it colmap_plan answers "no mapper fits" (boot error 03).
# Recorded in three places -- here and in both flatpak manifests
# (build-aux/flatpak/*.yml).
set(FUJINET_COMMIT "a60742cafd06fe3b90ac100dbafc1c032f644ee1")
set(FUJINET_URL "https://github.com/FujiNetWIFI/fujinet-firmware")

# coleco_provide_dependency(NAME <n> PATH <p> SENTINEL <file> OVERRIDE <VAR>
#                           RESULT <out>
#                           [URL <u> COMMIT <sha>]        # git dependency
#                           [ARCHIVE <url> SHA256 <hash> [STRIP <dir>]])
#
# SENTINEL is a path inside the checkout that only exists once the sources are
# really there -- an empty submodule directory is otherwise indistinguishable
# from a populated one, and a half-extracted archive from a complete one.
function(coleco_provide_dependency)
  cmake_parse_arguments(DEP ""
    "NAME;PATH;URL;COMMIT;ARCHIVE;SHA256;STRIP;SENTINEL;OVERRIDE;RESULT" ""
    ${ARGN})

  # 1. Explicit override: a checkout the developer maintains themselves.
  set(_override "")
  if(DEFINED ${DEP_OVERRIDE})
    set(_override "${${DEP_OVERRIDE}}")
  elseif(DEFINED ENV{${DEP_OVERRIDE}})
    set(_override "$ENV{${DEP_OVERRIDE}}")
  endif()
  if(_override)
    if(NOT EXISTS "${_override}/${DEP_SENTINEL}")
      message(FATAL_ERROR
        "${DEP_OVERRIDE}=${_override} does not look like a ${DEP_NAME} "
        "checkout (no ${DEP_SENTINEL}).")
    endif()
    message(STATUS "${DEP_NAME}: using ${_override} (${DEP_OVERRIDE})")
    set(${DEP_RESULT} "${_override}" PARENT_SCOPE)
    return()
  endif()

  set(_path "${CMAKE_SOURCE_DIR}/${DEP_PATH}")

  if(NOT EXISTS "${_path}/${DEP_SENTINEL}" AND DEP_ARCHIVE)
    # 2a. Archive dependency: download the pin and unpack it.
    #
    # Extract into a scratch directory first and move the result into place
    # only once it is complete, so an interrupted configure cannot leave a
    # partial tree that the sentinel test would go on to accept.
    set(_dl "${CMAKE_BINARY_DIR}/_deps/${DEP_NAME}.archive")
    set(_tmp "${CMAKE_BINARY_DIR}/_deps/${DEP_NAME}-extract")

    if(NOT EXISTS "${_dl}")
      message(STATUS "${DEP_NAME}: downloading ${DEP_ARCHIVE}")
      file(DOWNLOAD "${DEP_ARCHIVE}" "${_dl}"
           EXPECTED_HASH SHA256=${DEP_SHA256}
           TLS_VERIFY ON
           STATUS _dl_status)
      list(GET _dl_status 0 _dl_rc)
      if(NOT _dl_rc EQUAL 0)
        list(GET _dl_status 1 _dl_msg)
        file(REMOVE "${_dl}")
        message(FATAL_ERROR
          "Could not download ${DEP_NAME} from ${DEP_ARCHIVE}: ${_dl_msg}\n"
          "Download it by hand and unpack it, then point ${DEP_OVERRIDE} at "
          "the result.")
      endif()
    endif()

    file(REMOVE_RECURSE "${_tmp}")
    file(MAKE_DIRECTORY "${_tmp}")
    file(ARCHIVE_EXTRACT INPUT "${_dl}" DESTINATION "${_tmp}")

    set(_extracted "${_tmp}")
    if(DEP_STRIP)
      set(_extracted "${_tmp}/${DEP_STRIP}")
    endif()
    if(NOT EXISTS "${_extracted}/${DEP_SENTINEL}")
      message(FATAL_ERROR
        "${DEP_NAME} archive did not contain ${DEP_STRIP}/${DEP_SENTINEL} "
        "(${DEP_ARCHIVE}).")
    endif()

    file(REMOVE_RECURSE "${_path}")
    get_filename_component(_parent "${_path}" DIRECTORY)
    file(MAKE_DIRECTORY "${_parent}")
    file(RENAME "${_extracted}" "${_path}")
    file(REMOVE_RECURSE "${_tmp}")

  elseif(NOT EXISTS "${_path}/${DEP_SENTINEL}")
    find_package(Git QUIET)
    if(NOT GIT_FOUND)
      message(FATAL_ERROR
        "${DEP_NAME} is missing and git is not installed. Either install git "
        "or unpack ${DEP_URL} (commit ${DEP_COMMIT}) into ${DEP_PATH}.")
    endif()

    # 2b. Submodule checkout -- but ONLY when this path is actually a
    # registered submodule. Attempting it otherwise prints two lines of
    # "error: pathspec ... did not match any file(s) known to git" per
    # dependency on every fresh configure, and then silently falls through to
    # the clone below. The build was fine; the output said otherwise, which
    # is its own kind of bug.
    set(_is_submodule FALSE)
    if(EXISTS "${CMAKE_SOURCE_DIR}/.gitmodules")
      file(READ "${CMAKE_SOURCE_DIR}/.gitmodules" _gitmodules)
      string(FIND "${_gitmodules}" "path = ${DEP_PATH}" _found)
      if(NOT _found EQUAL -1)
        set(_is_submodule TRUE)
      endif()
    endif()

    if(_is_submodule AND EXISTS "${CMAKE_SOURCE_DIR}/.git")
      # --filter=blob:none keeps the fetch to the history the build needs;
      # fujinet-firmware is a large repository.
      message(STATUS "${DEP_NAME}: fetching submodule ${DEP_PATH}")
      execute_process(
        COMMAND ${GIT_EXECUTABLE} submodule update --init --filter=blob:none
                -- "${DEP_PATH}"
        WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
        RESULT_VARIABLE _rc)
      if(NOT _rc EQUAL 0)
        # Older servers/mirrors may refuse partial clones.
        execute_process(
          COMMAND ${GIT_EXECUTABLE} submodule update --init -- "${DEP_PATH}"
          WORKING_DIRECTORY "${CMAKE_SOURCE_DIR}"
          RESULT_VARIABLE _rc)
      endif()
    endif()

    if(NOT EXISTS "${_path}/${DEP_SENTINEL}")
      # 3. No git metadata (tarball): clone the pin outright.
      message(STATUS "${DEP_NAME}: cloning ${DEP_URL} @ ${DEP_COMMIT}")
      file(REMOVE_RECURSE "${_path}")
      execute_process(
        COMMAND ${GIT_EXECUTABLE} clone --filter=blob:none "${DEP_URL}" "${_path}"
        RESULT_VARIABLE _rc)
      if(_rc EQUAL 0)
        execute_process(
          COMMAND ${GIT_EXECUTABLE} -c advice.detachedHead=false checkout
                  --quiet "${DEP_COMMIT}"
          WORKING_DIRECTORY "${_path}"
          RESULT_VARIABLE _rc)
      endif()
    endif()
  endif()

  if(NOT EXISTS "${_path}/${DEP_SENTINEL}")
    if(DEP_ARCHIVE)
      message(FATAL_ERROR
        "Could not provide ${DEP_NAME}. Unpack ${DEP_ARCHIVE} into "
        "${DEP_PATH}, or point ${DEP_OVERRIDE} at an existing checkout.")
    else()
      message(FATAL_ERROR
        "Could not provide ${DEP_NAME}. Fetch it manually with\n"
        "    git submodule update --init ${DEP_PATH}\n"
        "or point ${DEP_OVERRIDE} at an existing checkout.")
    endif()
  endif()

  # Move a checkout that has drifted from the pin recorded here onto it. The
  # clone is made once, so without this a pin bump never reaches an existing
  # tree, a self-hosted CI runner's included: the build stays on the old
  # sources. A checkout with local changes is left alone, loudly; develop
  # through ADAMCORE_SRC / FUJINET_SRC instead.
  if(DEP_COMMIT AND EXISTS "${_path}/.git")
    find_package(Git QUIET)
    if(GIT_FOUND)
      execute_process(
        COMMAND ${GIT_EXECUTABLE} -C "${_path}" rev-parse HEAD
        OUTPUT_VARIABLE _head OUTPUT_STRIP_TRAILING_WHITESPACE
        ERROR_QUIET RESULT_VARIABLE _rc)
      if(_rc EQUAL 0 AND NOT _head STREQUAL DEP_COMMIT)
        execute_process(
          COMMAND ${GIT_EXECUTABLE} -C "${_path}" status --porcelain
                  --untracked-files=no
          OUTPUT_VARIABLE _dirty OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
        if(_dirty)
          message(WARNING
            "${DEP_NAME}: ${DEP_PATH} is at ${_head} with local changes, not "
            "the pin ${DEP_COMMIT} (cmake/Dependencies.cmake). Building it as "
            "it is.")
        else()
          message(STATUS "${DEP_NAME}: moving ${DEP_PATH} ${_head} -> ${DEP_COMMIT}")
          execute_process(
            COMMAND ${GIT_EXECUTABLE} -C "${_path}" cat-file -e "${DEP_COMMIT}^{commit}"
            RESULT_VARIABLE _have ERROR_QUIET)
          if(NOT _have EQUAL 0)
            execute_process(
              COMMAND ${GIT_EXECUTABLE} -C "${_path}" fetch --quiet
                      --filter=blob:none "${DEP_URL}" "${DEP_COMMIT}"
              RESULT_VARIABLE _rc)
          endif()
          execute_process(
            COMMAND ${GIT_EXECUTABLE} -c advice.detachedHead=false -C "${_path}"
                    checkout --quiet "${DEP_COMMIT}"
            RESULT_VARIABLE _rc)
          if(NOT _rc EQUAL 0)
            message(FATAL_ERROR
              "${DEP_NAME}: could not move ${DEP_PATH} to the pin ${DEP_COMMIT}. "
              "Delete ${DEP_PATH} to re-clone it, or point ${DEP_OVERRIDE} at a "
              "checkout.")
          endif()
        endif()
      endif()
    endif()
  endif()

  message(STATUS "${DEP_NAME}: ${_path}")
  set(${DEP_RESULT} "${_path}" PARENT_SCOPE)
endfunction()
