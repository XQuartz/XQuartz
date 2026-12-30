#!/bin/sh -x -e
# Note that the build system needs to be macOS 11.3 or newer, Intel or Apple Silicon
#
# Before building, be sure to checkout sources and configure the system:
#
# 1) Install the latest version of Xcode.
#
# 2) Use the the "install-or-update-macports.sh" script to install autoconf, automake,
#    pkgconfig, glibtool, and meson to ${BUILD_TOOLS_PREFIX_STD} and cmake to
#    ${BUILD_TOOLS_PREFIX_CMAKE}.
#
# 3) Make sure the ${BUILD_TOOLS_PREFIX_*}/{lib,share}/pkgconfig directories are moved
#    aside or they will interfere.  The "install-or-update-macports.sh" script will
#    manage these directories for you, moving them aside on completion and back on
#    future updates.
#
# 4) Setup authentication for notarytool with one of the following options:
#    4a) Create an app-specific password for notarytool at appleid.apple.com.  Save this as pkg/notarytool.user and pkg/notarytool.password
#    4b) Create an API Key as documented at https://developer.apple.com/documentation/appstoreconnectapi/creating_api_keys_for_app_store_connect_api
#        Save this as pkg/notarytool.user and pkg/notarytool.password
#
# 5) Add credential files to the pkg sundirectory:
#        pkg/notarytool.* (see #4 above)
#        pkg/sparkle_eddsa_priv.key
#        pkg/github.token (see https://docs.github.com/en/articles/creating-an-access-token-for-command-line-use)
#        pkg/github.user
#
# 6) Ensure the macOS keychain contains the private key for our Developer ID certificates.
#    Add the intermediate CA certificate (https://www.apple.com/certificateauthority/)
#    to the system keychain because we use `sudo codesign ...`
#
# 7) To build for i386, you need the macOS 10.13 SDK because all SDKs that Apple shipped
#    with arm64 support did not contain i386 slices.  You can get the archived
#    MacOSX10.13.sdk from an Xcode 9.4.1 (see https://xcodereleases.com)
#
# 8) Additionally, Xcode 15 and newer no longer support compiling for i386, so you will
#    need to install a legacy version of Xcode with i386 support.  You can get the links
#    https://xcodereleases.com.  Install it to /Applications/OlderXcodes/Xcode-14.2.app or
#    adjust the XCODE_i386 variable below.  Note 14.3.1 has issues running on newer macOS,
#    but the toolchain itself seems to still work fine.  If this xcrun issue becomes a
#    problem, 14.2 might be a good option to try because it didn't fail here:
#      $ DEVELOPER_DIR=/Applications/OlderXcodes/Xcode-14.3.1.app/Contents/Developer xcrun -f clang++
#      Error loading required libraries. If there is an ongoing installation please wait for it to complete. Otherwise reinstall. (dlopen(@rpath/libxcodebuildLoader.dylib, 0x0001): Symbol not found: __ZN38pxrInternal_v0_21__aapl__pxrReserved__11TfSingletonINS_15TfDiagnosticMgrEE15_CreateInstanceEv
#      Referenced from: <718775DA-E2F8-3DF0-8F50-8738F68B8C24> /Applications/Xcodes/Customer/Xcode-14.3.1.app/Contents/SystemFrameworks/USDKit.framework/Versions/A/USDKit
#      Expected as weak-def export from some loaded dylib)
#      xcrun: error: unable to locate xcodebuild, please make sure the path to the Xcode folder is set correctly!
#      xcrun: error: You can set the path to the Xcode folder using /usr/bin/xcode-select -switch
#
#   Xcode 14.3.1 and later (until atleast 26.3) also have some issue stripping libGLESv1_CM.1.dylib:
#       rdar://173113396 (strip reports "fatal error: indirect symbol table entry 1 (past the end of the symbol table)")
#
# To update a submodule to a newer version, just checkout the appropriate
# branch in the submodule and then commit the changed hash at the top level.
#
# KosmicKrisp needs the macOS 26 SDK (Metal 4).  A build machine with an older SDK cannot build it, so a machine
# with a newer SDK builds the KosmicKrisp content into a tarball (--kk), and the primary build machine installs that
# tarball (--using-kk).  Both machines need the same checkout.

usage() {
    cat <<EOF
Usage: ${0} [options]

  --ship                       Build a shipping package.  Sign, notarize and upload without prompting.  Without this
                               option, the script stops before it strips and signs the content.
  --project <project subpath>  Build only this project, for example src/mesa/mesa.  Repeat the option to build
                               more than one project.
  --resume-project <project subpath>
                               Skip all projects before this one.
  --kk <tarball>               Build the KosmicKrisp content into this tarball.  This needs the macOS 26 SDK or newer.
                               The default is KosmicKrisp-DSTROOT.tar.bz2 in the build directory when the SDK is
                               macOS 26 or newer.
  --using-kk <tarball>         Install the KosmicKrisp content from this tarball, which a machine with a newer SDK
                               built, and do not build KosmicKrisp.  The default is KosmicKrisp-DSTROOT.tar.bz2 in the
                               build directory when the SDK is older than macOS 26.  The tarball must exist then.
  --skip-kk                    Do not build or install KosmicKrisp.  Use this on a machine with an older SDK that has
                               no tarball.  The package then has no KosmicKrisp Vulkan driver, so this cannot be used
                               with --ship.
EOF
}

option_die() {
    echo "${@}" >&2
    usage >&2
    exit 2
}

SHIP=NO
SKIP_KK=NO
PROJECTS=""
RESUME_PROJECT=""
RESUME_REACHED=NO
KK_TARBALL_OUT=""
KK_TARBALL_IN=""

while [ $# -gt 0 ] ; do
    case "${1}" in
    --ship)
        SHIP=YES
        ;;
    --skip-kk)
        SKIP_KK=YES
        ;;
    --project|--resume-project|--kk|--using-kk)
        [ $# -ge 2 ] || option_die "${1} needs an argument"
        case "${1}" in
        --project)
            PROJECTS="${PROJECTS} ${2%/}"
            ;;
        --resume-project)
            [ -z "${RESUME_PROJECT}" ] || option_die "--resume-project can be given only once"
            RESUME_PROJECT="${2%/}"
            ;;
        --kk)
            KK_TARBALL_OUT="${2}"
            ;;
        --using-kk)
            KK_TARBALL_IN="${2}"
            ;;
        esac
        shift
        ;;
    -h|--help)
        usage
        exit 0
        ;;
    *)
        option_die "Unknown option: ${1}"
        ;;
    esac
    shift
done

# A project name that nothing builds would otherwise select nothing and report success after a long run.
for project in ${PROJECTS} ${RESUME_PROJECT} ; do
    if [ "${project}" != "src/Sparkle" ] && \
       ! grep -Eq "^do_(meson|autotools|cmake)_build ${project} " "${0}" ; then
        option_die "Unknown project: ${project}"
    fi
done

[ -z "${KK_TARBALL_OUT}" -o -z "${KK_TARBALL_IN}" ] || option_die "--kk and --using-kk cannot be used together"
if [ "${SKIP_KK}" == "YES" -a -n "${KK_TARBALL_OUT}${KK_TARBALL_IN}" ] ; then
    option_die "--skip-kk cannot be used with --kk or --using-kk"
fi
if [ "${SHIP}" == "YES" -a "${SKIP_KK}" == "YES" ] ; then
    option_die "--ship cannot be used with --skip-kk, because a shipping package needs KosmicKrisp"
fi

SDK_VERSION=$(xcrun --sdk macosx --show-sdk-version) || option_die "Could not find the SDK version"
SDK_MAJOR_VERSION=${SDK_VERSION%%.*}
KK_TARBALL_DEFAULT="$(pwd)/KosmicKrisp-DSTROOT.tar.bz2"

if [ "${SKIP_KK}" == "YES" ] ; then
    echo "Skipping KosmicKrisp."
elif [ "${SDK_MAJOR_VERSION}" -ge 26 ] ; then
    # Build KosmicKrisp here and keep its content for the machines with an older SDK, unless a tarball is given.
    if [ -z "${KK_TARBALL_IN}" ] ; then
        KK_TARBALL_OUT="${KK_TARBALL_OUT:-${KK_TARBALL_DEFAULT}}"
    fi
else
    if [ -n "${KK_TARBALL_OUT}" ] ; then
        option_die "--kk needs the macOS 26 SDK or newer, and this machine has the macOS ${SDK_VERSION} SDK"
    fi
    KK_TARBALL_IN="${KK_TARBALL_IN:-${KK_TARBALL_DEFAULT}}"
fi

if [ -n "${KK_TARBALL_IN}" -a ! -f "${KK_TARBALL_IN}" ] ; then
    echo "The KosmicKrisp tarball ${KK_TARBALL_IN} does not exist." >&2
    echo "The macOS ${SDK_VERSION} SDK cannot build KosmicKrisp.  Build it with --kk on a machine with the" >&2
    echo "macOS 26 SDK or newer, copy the tarball here, and pass it with --using-kk.  Or pass --skip-kk." >&2
    exit 2
fi

# Ask for sudo upfront
sudo -v

# Keep-alive: update timestamp until script finishes
while true; do sudo -n true; sleep 60; kill -0 "$$" || exit; done 2>/dev/null &

PREFIX=/opt/X11
# Demos and test programs.  They are installed on the build machine but not shipped (see do_removals).
DEMOS_PREFIX=/opt/X11demos
BUILD_TOOLS_PREFIX_STD="/opt/buildX11"
BUILD_TOOLS_PREFIX_CMAKE="/opt/buildX11-cmake"
# Vulkan headers and glslang.  This is separate from the MacPorts-managed ${BUILD_TOOLS_PREFIX_STD}.
BUILD_TOOLS_PREFIX_VULKAN="/opt/buildX11-Vulkan"
APPLICATION_PATH=/Applications/Utilities
IDENTIFIER_PREFIX=org.xquartz

CODESIGN_ASC_PROVIDER="NA574AWV7E"
CODESIGN_IDENTITY_APP="Developer ID Application: Apple Inc. - XQuartz (${CODESIGN_ASC_PROVIDER})"
CODESIGN_IDENTITY_PKG="Developer ID Installer: Apple Inc. - XQuartz (${CODESIGN_ASC_PROVIDER})"

APPLICATION_VERSION=2.9.1
APPLICATION_VERSION_STRING=2.9.0_beta2

XCODE_i386=/Applications/OlderXcodes/Xcode-14.2.app
SDKROOT_i386=/Library/Developer/CommandLineTools/SDKs/MacOSX10.13.sdk

SDKROOT_XQUARTZ_OVERLAY=/Library/Developer/CommandLineTools/SDKs/XQuartzUpdates.sdk

SPARKLE_PUBLIC_EDKEY="pgjiBdCBJJg1rSqFR3GtMPXaRKcU9Jjeh6OqfkH4j+8="
if [ "${APPLICATION_VERSION_STRING}" != "${APPLICATION_VERSION_STRING/alpha/}" ] ; then
    SPARKLE_FEED_URL="https://www.xquartz.org/releases/sparkle-r1/alpha.xml"
elif [ "${APPLICATION_VERSION_STRING}" != "${APPLICATION_VERSION_STRING/beta/}" ] ; then
    SPARKLE_FEED_URL="https://www.xquartz.org/releases/sparkle-r1/beta.xml"
elif [ "${APPLICATION_VERSION_STRING}" != "${APPLICATION_VERSION_STRING/rc/}" ] ; then
    SPARKLE_FEED_URL="https://www.xquartz.org/releases/sparkle-r1/rc.xml"
else
    SPARKLE_FEED_URL="https://www.xquartz.org/releases/sparkle-r1/release.xml"
fi

if [ "${APPLICATION_VERSION_STRING}" != "${APPLICATION_VERSION_STRING/alpha/}" ] ; then
    # Alpha builds use ASan
#    SANITIZER_CONFIGS="EXEC LIB"

#    SANITIZER_CFLAGS="-fsanitize=address"
#    SANITIZER_LIBS="libclang_rt.asan_osx_dynamic.dylib"

    OPT_CFLAGS="-O0 -fno-optimize-sibling-calls -fno-omit-frame-pointer"

    # ASan requires use to not use -D_FORTIFY_SOURCE=2, or it can lead to false-positives
    HARDENING_CFLAGS="-fstack-protector-all"
    export MACOSX_DEPLOYMENT_TARGET=10.13
elif [ "${APPLICATION_VERSION_STRING}" != "${APPLICATION_VERSION_STRING/beta/}" ] ; then
    # Beta builds use ASan for the main executables
#    ASan is disabled while looking into rdar://182310802
#    SANITIZER_CONFIGS="EXEC"

#    SANITIZER_CFLAGS="-fsanitize=address"
#    SANITIZER_LIBS="libclang_rt.asan_osx_dynamic.dylib"

    # Beta builds use full stack protection and disable optimizations
    OPT_CFLAGS="-O0 -fno-optimize-sibling-calls -fno-omit-frame-pointer"
    HARDENING_CFLAGS="-fstack-protector-all"
    export MACOSX_DEPLOYMENT_TARGET=10.13
else
    # Release-candidate and Release builds
    OPT_CFLAGS="-Os"
    HARDENING_CFLAGS="-fstack-protector-strong -D_FORTIFY_SOURCE=2"
    export MACOSX_DEPLOYMENT_TARGET=10.13
fi

DEFAULT_MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET}"

if [ -n "${SANITIZER_CONFIGS}" ] ; then
    SANITIZER_LIB_DIR_SRC=$(echo $(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/clang/*/lib/darwin | awk '{print $2}')
    if [[ -z "${SANITIZER_LIB_DIR_SRC}" ]] ; then
        SANITIZER_LIB_DIR_SRC=$(echo $(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/clang/*/lib/darwin)
    fi

    SANITIZER_LIB_DIR="${PREFIX}/lib/sanitizers"
    SANITIZER_LDFLAGS="-Wl,-rpath,${SANITIZER_LIB_DIR}"
    for dylib in ${SANITIZER_LIBS} ; do
        SANITIZER_LDFLAGS="${SANITIZER_LDFLAGS} -Wl,${SANITIZER_LIB_DIR}/${dylib}"
    done
fi

ARCHS_EXEC="arm64 x86_64"
ARCHS_LIB="${ARCHS_EXEC}"
ARCHS_LIB_BINCOMPAT_2_7="x86_64"
ARCHS_LLVM="${ARCHS_EXEC}"
# zink and the Vulkan loader are not built for the i386 slice
ARCHS_VULKAN="${ARCHS_EXEC}"
# KosmicKrisp needs Apple silicon.  Its shader compilers run on the build machine, so their libraries need no x86_64
# slice.
ARCHS_KOSMICKRISP="arm64"

if [ -d "${SDKROOT_i386}" -a -d "${XCODE_i386}" ] ; then
    ARCHS_LIB="${ARCHS_LIB} i386"
    ARCHS_LIB_BINCOMPAT_2_7="${ARCHS_LIB_BINCOMPAT_2_7} i386"
    STRIP="${XCODE_i386}/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/strip"
else
    STRIP="/usr/bin/strip"
    echo "This build will not be distributable due to lack of i386 support."
    [ "${SHIP}" != "YES" ] || die "--ship needs i386 support, because this build would not be distributable."
fi

DEBUG_CFLAGS="-g3 -gdwarf-2"
MAKE="gnumake"
MAKE_OPTS="V=1 -j$(sysctl -n hw.activecpu)"

BASE_DIR=$(pwd)

PRODUCTS_DIR=${BASE_DIR}/products
mkdir -p ${PRODUCTS_DIR}

DESTDIR=${PRODUCTS_DIR}/XQuartz.dest
PKG_ROOT=${PRODUCTS_DIR}/XQuartz.signed
SYM_ROOT=${PRODUCTS_DIR}/XQuartz.symbols

WARNING_CFLAGS="-Werror=unguarded-availability-new -Werror=objc-method-access"

# Don't let startx use openssl from /opt/buildX11 (https://github.com/XQuartz/XQuartz/issues/29)
export ac_cv_path_OPENSSL=/usr/bin/openssl

# timespec_get() was added in macOS 10.15
export ac_cv_func_timespec_get=no

export XMLTO=${BUILD_TOOLS_PREFIX_STD}/bin/xmlto
export ASCIIDOC=${BUILD_TOOLS_PREFIX_STD}/bin/asciidoc
export DOXYGEN=${BUILD_TOOLS_PREFIX_STD}/bin/doxygen
export FOP=${BUILD_TOOLS_PREFIX_STD}/bin/fop
export FOP_OPTS="-Xmx2048m -Djava.awt.headless=true"
export GROFF=${BUILD_TOOLS_PREFIX_STD}/bin/groff
export PS2PDF=${BUILD_TOOLS_PREFIX_STD}/bin/ps2pdf

export PATH="${PREFIX}/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PKG_CONFIG_PATH="${PREFIX}/share/pkgconfig:${PREFIX}/lib/pkgconfig"
export FONTPATH="${PREFIX}/share/fonts/misc/,${PREFIX}/share/fonts/TTF/,${PREFIX}/share/fonts/OTF,${PREFIX}/share/fonts/Type1/,${PREFIX}/share/fonts/75dpi/:unscaled,${PREFIX}/share/fonts/100dpi/:unscaled,${PREFIX}/share/fonts/75dpi/,${PREFIX}/share/fonts/100dpi/,/Library/Fonts,${PREFIX}/share/system_fonts"
export ACLOCAL="aclocal -I ${PREFIX}/share/aclocal -I ${BUILD_TOOLS_PREFIX_STD}/share/aclocal -I ${BUILD_TOOLS_PREFIX_STD}/share/gettext/m4"

die() {
    echo "${@}" >&2
    exit 1
}

first() {
    local all="${@}"
    echo "${all%% *}"
}

last() {
    local all="${@}"
    echo "${all##* }"
}

has() {
    local target=${1}
    shift || return 1

    for s in "${@}"; do
        if [ "${target}" == "${s}" ] ; then
            return 0
        fi
    done
    return 1
}

remove() {
    local target=${1}
    local result=""
    shift || return 0

    for s in "${@}"; do
        if [ "${target}" != "${s}" ] ; then
            result="${result:+${result} }${s}"
        fi
    done
    echo "${result}"
}

# Whether to build the project at this subpath, as selected by --project and --resume-project.  A skipped project
# returns false.  Call it for a step in the order of the steps, because --resume-project selects the steps that follow
# the first call for its project.
selected() {
    local project=${1%/}

    if [ -n "${RESUME_PROJECT}" -a "${RESUME_REACHED}" != "YES" ] ; then
        [ "${project}" == "${RESUME_PROJECT}" ] || return 1
        RESUME_REACHED=YES
    fi

    [ -z "${PROJECTS}" ] || has "${project}" ${PROJECTS}
}

# Look for <project_dir>.confopt.<arch> first, falling back to <project_dir>.confopt,
# falling back to /dev/null if neither exists.
find_confopt_file() {
    local project_dir=${1}
    local arch=${2}
    local confopt_file="${project_dir}.confopt.${arch}"

    [ -f "${confopt_file}" ] || confopt_file="${project_dir}.confopt"
    [ -f "${confopt_file}" ] || confopt_file=/dev/null

    echo "${confopt_file}"
}

setup_environment() {
    local config=${1}
    shift
    local archs=${@}
    local cpp_arch_flags

    # KosmicKrisp uses Metal 4 unconditionally, which needs macOS 26.
    if [ "${config}" == "KOSMICKRISP" ] ; then
        export MACOSX_DEPLOYMENT_TARGET=26.0
    else
        export MACOSX_DEPLOYMENT_TARGET="${DEFAULT_MACOSX_DEPLOYMENT_TARGET}"
    fi
    local arch_flags="-target fat-apple-macos${MACOSX_DEPLOYMENT_TARGET}"
    local sdkdir

    for arch in ${archs} ; do
        arch_flags="${arch_flags} -arch ${arch}"
    done

    if has i386 ${archs} ; then
        sdkdir=${SDKROOT_i386}
        cpp_arch_flags="-arch i386"
    fi

    export CPPFLAGS="${sdkdir:+-isysroot ${sdkdir}} ${cpp_arch_flags} -I${PREFIX}/include -F${APPLICATION_PATH}/XQuartz.app/Contents/Frameworks -DFAIL_HARD"
    export CFLAGS="${sdkdir:+-isysroot ${sdkdir}} ${arch_flags} ${OPT_CFLAGS} ${DEBUG_CFLAGS} ${HARDENING_CFLAGS} ${WARNING_CFLAGS}"
    export LDFLAGS="${sdkdir:+-isysroot ${sdkdir}} ${arch_flags} -L${PREFIX}/lib -F${APPLICATION_PATH}/XQuartz.app/Contents/Frameworks"

    if [[ -d "${SDKROOT_XQUARTZ_OVERLAY}" ]] ; then
        export CPPFLAGS="${CPPFLAGS} -I${SDKROOT_XQUARTZ_OVERLAY}/usr/include"
        export LDFLAGS="${LDFLAGS} -L${SDKROOT_XQUARTZ_OVERLAY}/usr/lib"
    fi

    if ! has i386 ${archs} && has ${config} ${SANITIZER_CONFIGS}; then
        export CFLAGS="${CFLAGS} ${SANITIZER_CFLAGS}"
        export LDFLAGS="${LDFLAGS} ${SANITIZER_LDFLAGS}"
    fi

    export CXXFLAGS="${CFLAGS}"
    export OBJCFLAGS="${CFLAGS}"
    export OBJCXXFLAGS="${CFLAGS}"

    if has i386 ${archs} ; then
        export CC="${XCODE_i386}/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"
        export CXX="${XCODE_i386}/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang++"
        export OBJC="${XCODE_i386}/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang"
    else
        export CC="/usr/bin/clang"
        export CXX="/usr/bin/clang++"
        export OBJC="/usr/bin/clang"
    fi

    # meson is strict about it's toolchain names, especially relevant when cross-compiling.
    # The machine doing the building is the build machine, and the tools
    # it uses for the build are CC_FOR_BUILD/CXX_FOR_BUILD
    # https://mesonbuild.com/Reference-tables.html#Environment-variables-per-machine
    export CC_FOR_BUILD="${CC}"
    export CXX_FOR_BUILD="${CXX}"

    # For static analysis if we want to do it
    #SCAN_BUILD="scan-build-mp-10 -v -V -o clang.d --use-cc=${CC} --use-c++=${CXX}"
}

do_patches() {
    local patchdir="${1}"
    if [ -d "${patchdir}" -a ! -f "${patchdir}/applied" ] ; then
        for patch in "${patchdir}"/* ; do
            patch -p1 < "${patch}" || die "Unable to apply patch ${patch}"
        done
        touch "${patchdir}/applied"
    fi
}

# Precondition for all do_*_build():
#   $1 is the module to build
#
# Postcondition:
#   Object files are left in place.
#   Content is installed to DESTDIR and the live filesystem.
#
# Options:
#   SCAN_BUILD can be set for static analysis
#   SKIP_CLEAN can be set to YES
#   SKIP_AUTORECONF can be set to YES
do_autotools_build() {
    selected "${1}" || return 0

    local project_dir="${BASE_DIR}/${1}"
    local config=${2}
    # do_autotools_build_sub reads install_prefix through bash's dynamic scoping.
    local install_prefix=${3:-${PREFIX}}
    local variable="ARCHS_${config}"
    local archs=${!variable}

    local patches_dir="${project_dir}.patches"

    cd "${project_dir}" || die "Could not change directory to ${project_dir}"

    export PATH="${PREFIX}/bin:${BUILD_TOOLS_PREFIX_STD}/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    PROJECT=$(basename $(pwd))

    do_patches "${patches_dir}"

    case ${PROJECT} in
    xterm)
        ;;
    *)
        if [ ! -f configure -o "${SKIP_AUTORECONF}" != "YES" ] ; then
            # With more recent tools, the m4 directory isn't created and is an error if not present... /shrug
            mkdir -p m4
            autoreconf -fvi || die "Unable to autoreconf in $(pwd)"
        fi
        ;;
    esac

    # Cleanup the universal hack directories
    sudo rm -rf "${DESTDIR}".lipo.*

    if ! has i386 ${archs} ; then
        # x86_64 and arm64 can always be built together
        do_autotools_build_sub fat "$(find_confopt_file "${project_dir}" fat)" ${config} ${archs}
    elif ! has arm64 ${archs} && ! has ${config} ${SANITIZER_CONFIGS} ; then
        # i386 and x86_64 can be built together (against the older SDK) if we
        # don't also need an arm64 slice (eg: legacy bincompat dylibs)
        do_autotools_build_sub fat "$(find_confopt_file "${project_dir}" fat)" ${config} ${archs}
    else
        # We need to build an x86_64 slice along with i386 in order for it to execute on Apple Silicon Macs
        do_autotools_build_sub noarm "$(find_confopt_file "${project_dir}" noarm)" ${config} $(remove arm64 ${archs})
        do_autotools_build_sub no32 "$(find_confopt_file "${project_dir}" no32)" ${config} $(remove i386 ${archs})
        do_lipo noarm i386 no32 "$(remove i386 ${archs})"
    fi

    case ${PROJECT} in
    libXaw8|libXp|libXevie|libXfontcache|libxkbui|libXTrap|libXxf86misc)
        # These projects exist for bincompat reasons only.  Only ship libraries
        sudo rm -rf "${DESTDIR}.lipo.fat${PREFIX}/"{bin,include,share,lib/pkgconfig}
        for f in ${DESTDIR}.lipo.fat${PREFIX}/lib/* ; do
            [ -h "${f}" ] && sudo rm "${f}"
        done
        ;;
    esac

    # Remove LC_RPATHs that the compiler adds for sanitizers (we set our own)
    find "${DESTDIR}.lipo.fat" -type f | while read file ; do
        if /usr/bin/file "${file}" | grep -q "Mach-O" ; then
            if has ${config} ${SANITIZER_CONFIGS} ; then
                sudo install_name_tool -delete_rpath "${SANITIZER_LIB_DIR_SRC}" "${file}" >& /dev/null || true
            fi
        fi
    done

    sudo ditto "${DESTDIR}.lipo.fat" "${DESTDIR}"
    sudo ditto "${DESTDIR}.lipo.fat" /

    # Cleanup the universal hack directories
    sudo rm -rf "${DESTDIR}".lipo.*

    export PATH="${PREFIX}/bin:/usr/bin:/bin:/usr/sbin:/sbin"
}

do_autotools_build_sub() {
    local set=$1
    shift
    local confopt_file=${1}
    shift
    local config=${1}
    shift
    local archs=${@}

    setup_environment ${config} ${archs} || die "Failed to setup environment"

    ${SCAN_BUILD} ./configure --prefix=${install_prefix} --disable-static --enable-docs --enable-devel-docs --enable-builddocs --with-doxygen --with-xmlto --with-fop $(eval echo $(cat "${confopt_file}")) || die "Could not configure in $(pwd)"

    [[ "${SKIP_CLEAN}" == "YES" && "${set}" == "fat" ]] || ${MAKE} clean || die "Unable to make clean in $(pwd)"

    ${SCAN_BUILD} ${MAKE} ${MAKE_OPTS} || die "Could not make in $(pwd)"

    sudo ${MAKE} install DESTDIR=${DESTDIR}.lipo.${set} || die "Could not make install in $(pwd)"

    # Prune the .la files that we don't want
    sudo rm -f ${DESTDIR}.lipo.${set}${install_prefix}/lib/*.la
}

# Lipo out multiple ${DESTDIR}.<set> into ${DESTDIR}.fat
# do_lipo <set 1> <archs 1> [... <set n> <archs n>]
do_lipo() {
    local sets=""
    local archs=""
    local input_files=""

    # Thin out our sets to just the archs we want from each set.
    # This is because we can have x86_64 in both i386+x86_64 and arm64+x86_64
    while true ; do
        set=$1
        shift || break
        archs=$1
        shift || die "Invalid usage of do_lipo"

        sets="${sets} ${set}"

        pushd "${DESTDIR}.lipo.${set}"
        find . -type f | while read file ; do
            if /usr/bin/file "${file}" | egrep -q "(Mach-O|ar archive)" ; then
                for arch in $(lipo -archs "${file}") ; do
                    if ! has ${arch} ${archs} ; then
                        sudo lipo -remove ${arch} -output ${file}.lipo_result ${file} || die "lipo failed to remove ${arch} from ${file}"
                        sudo mv ${file}.lipo_result ${file} || die "failed to move lipo result back"
                    fi
                done
            fi
        done
        popd
    done

    # Now lipo everything together
    sudo cp -a "${DESTDIR}.lipo.$(first ${sets})" "${DESTDIR}.lipo.fat"

    pushd "${DESTDIR}.lipo.fat"
    find . -type f | while read file ; do
        if /usr/bin/file "${file}" | egrep -q "(Mach-O|ar archive)" ; then
            unset input_files
            for set in ${sets} ; do
                # Only some sets install a file such as the arm64-only KosmicKrisp ICD.
                [ -e "${DESTDIR}.lipo.${set}/${file}" ] || continue
                input_files="${input_files} ${DESTDIR}.lipo.${set}/${file}"
            done
            sudo lipo -create -output "${file}" ${input_files} || die "lipo failed to create ${file}"
        fi
    done
}

do_meson_build() {
    selected "${1}" || return 0

    local project_dir="${BASE_DIR}/${1}"
    local config=${2}
    # An optional variant builds the same project again with its own options and build directories.
    local variant=${3}
    local install_prefix=${4:-${PREFIX}}
    local variable="ARCHS_${config}"
    local archs=${!variable}

    local patches_dir="${project_dir}.patches"
    local confopt_base="${project_dir}${variant:+.${variant}}"
    local meson_cross_dir="${BASE_DIR}/meson_support/meson/cross"

    cd "${project_dir}" || die "Could not change directory to ${project_dir}"

    export PATH="${PREFIX}/bin:${BUILD_TOOLS_PREFIX_STD}/bin:${BUILD_TOOLS_PREFIX_VULKAN}/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    # The KosmicKrisp shader compilers link SPIRV-Tools and SPIRV-LLVM-Translator from the Vulkan prefix.
    local saved_pkg_config_path="${PKG_CONFIG_PATH}"
    if [ "${config}" == "KOSMICKRISP" ] ; then
        export PKG_CONFIG_PATH="${PKG_CONFIG_PATH}:${BUILD_TOOLS_PREFIX_VULKAN}/lib/pkgconfig"
    fi

    PROJECT=$(basename $(pwd))

    do_patches "${patches_dir}"

    # Cleanup the universal hack directories
    sudo rm -rf "${DESTDIR}".lipo.*

    # We need to do this hacky dance because of a bug in meson.
    # We need to configure meson as a cross compiler to build arm64 from x86_64
    # See https://mesonbuild.com/Cross-compilation.html
    # https://github.com/mesonbuild/meson/issues/8206
    for arch in ${archs} ; do
        setup_environment ${config} ${arch} || die "Failed to setup environment"
        local build_dir="build${variant:+.${variant}}.${arch}"
        meson ${build_dir} -Dprefix=${install_prefix} -Dbuild.pkg_config_path="${PKG_CONFIG_PATH}" $(eval echo $(cat "$(find_confopt_file "${confopt_base}" ${arch})")) --cross-file ${meson_cross_dir}/${arch}-darwin-xquartz || die "Could not configure in $(pwd)"
        ninja --verbose -C ${build_dir} || die "Failed to compile in $(pwd)"
        sudo DESTDIR="${DESTDIR}.lipo.${arch}" ninja --verbose -C ${build_dir} install || die "Failed to install in $(pwd)"


        # adjust LC_RPATHs
        if has ${config} ${SANITIZER_CONFIGS} ; then
            find "${DESTDIR}.lipo.${arch}" -type f | while read file ; do
                if /usr/bin/file "${file}" | grep -q "Mach-O" ; then

                    # remove LC_RPATHs that the compiler adds for sanitizers (we set our own)
                    sudo install_name_tool -delete_rpath "${SANITIZER_LIB_DIR_SRC}" "${file}" >& /dev/null || true

                fi
            done
        fi

        # Prune the .la files that we don't want
        sudo rm -f "${DESTDIR}.lipo.${arch}${install_prefix}/lib"/*.la
    done

    if [ "$(last ${archs})" == "$(first ${archs})" ] ; then
        sudo cp -a "${DESTDIR}.lipo.$(first ${archs})" "${DESTDIR}.lipo.fat"
    else
        local lipo_args=""
        for arch in ${archs} ; do
            lipo_args="${lipo_args} ${arch} ${arch}"
        done
        do_lipo ${lipo_args}
    fi

    sudo ditto "${DESTDIR}.lipo.fat" "${DESTDIR}"
    sudo ditto "${DESTDIR}.lipo.fat" /

    # Cleanup the universal hack directories
    sudo rm -rf "${DESTDIR}".lipo.*

    export PATH="${PREFIX}/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    export PKG_CONFIG_PATH="${saved_pkg_config_path}"
}

do_cmake_build() {
    selected "${1}" || return 0

    local project_dir="${BASE_DIR}/${1}"
    local config=${2}
    local source_subdir="${3:-.}"
    local variable="ARCHS_${config}"
    local archs=${!variable}
    local cmake_archs

    local patches_dir="${project_dir}.patches"

    cd "${project_dir}" || die "Could not change directory to ${project_dir}"

    export PATH="${PREFIX}/bin:${BUILD_TOOLS_PREFIX_CMAKE}/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    PROJECT=$(basename $(pwd))

    do_patches "${patches_dir}"

    # Cleanup the universal hack directories
    sudo rm -rf "${DESTDIR}".lipo.*

    for arch in ${archs} ; do
        setup_environment ${config} ${arch} || die "Failed to setup environment"
        mkdir -p "${project_dir}/build.${arch}" || die "Failed to create build directory: ${project_dir}/build.${arch}"
        cd "${project_dir}/build.${arch}" || die "Could not change directory to ${project_dir}/build.${arch}"

        if [ "${arch}" == "i386" ] ; then
            sdkdir=${SDKROOT_i386}
        else
            sdkdir=$(xcrun --show-sdk-path)
        fi

        cmake_archs=${arch}
        if [ "${arch}" == "i386" ] ; then
            cmake_archs="i386;x86_64"
        fi

        cmake -DCMAKE_INSTALL_PREFIX="${PREFIX}" \
              -DCMAKE_INSTALL_NAME_DIR="${PREFIX}/lib" \
              -DCMAKE_OSX_ARCHITECTURES="${cmake_archs}" \
              -DCMAKE_OSX_SYSROOT="${sdkdir}" \
              -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET}" \
              $(eval echo $(cat "$(find_confopt_file "${project_dir}" ${arch})")) "../${source_subdir}" || die "Could not configure in $(pwd)"

        ${SCAN_BUILD} ${MAKE} ${MAKE_OPTS} VERBOSE=1 || die "Could not make in $(pwd)"
        sudo ${MAKE} install DESTDIR=${DESTDIR}.lipo.${arch} VERBOSE=1 || die "Could not make install in $(pwd)"

        # Prune the .la files that we don't want
        sudo rm -f "${DESTDIR}.lipo.${arch}${PREFIX}/lib"/*.la
    done

    if [ "$(last ${archs})" == "$(first ${archs})" ] ; then
        sudo cp -a "${DESTDIR}.lipo.$(first ${archs})" "${DESTDIR}.lipo.fat"
    else
        local lipo_args=""
        for arch in ${archs} ; do
            lipo_args="${lipo_args} ${arch} ${arch}"
        done
        do_lipo ${lipo_args}
    fi

    sudo ditto "${DESTDIR}.lipo.fat" "${DESTDIR}"
    sudo ditto "${DESTDIR}.lipo.fat" /

    # Cleanup the universal hack directories
    sudo rm -rf "${DESTDIR}".lipo.*

    export PATH="${PREFIX}/bin:/usr/bin:/bin:/usr/sbin:/sbin"
}

# Install the KosmicKrisp Vulkan driver.  Its build content goes to its own root, so a tarball of it can serve a build
# machine that cannot build KosmicKrisp.  A machine with an older SDK installs the tarball of a newer machine instead.
do_kosmickrisp() {
    local kk_root="${PRODUCTS_DIR}/KosmicKrisp.dest"
    local saved_destdir="${DESTDIR}"

    [ "${SKIP_KK}" != "YES" ] || return 0
    selected src/mesa/mesa || return 0

    sudo rm -rf "${kk_root}"

    if [ -n "${KK_TARBALL_IN}" ] ; then
        sudo mkdir -p "${kk_root}"
        sudo tar -xpf "${KK_TARBALL_IN}" -C "${kk_root}" || die "Could not extract ${KK_TARBALL_IN}"
        sudo ditto "${kk_root}" /
    else
        DESTDIR="${kk_root}"
        do_meson_build src/mesa/mesa KOSMICKRISP kosmickrisp
        DESTDIR="${saved_destdir}"
    fi

    sudo ditto "${kk_root}" "${DESTDIR}"

    if [ -n "${KK_TARBALL_OUT}" ] ; then
        sudo tar -cjf "${KK_TARBALL_OUT}" -C "${kk_root}" . || die "Could not create ${KK_TARBALL_OUT}"
        sudo chown "$(id -u):$(id -g)" "${KK_TARBALL_OUT}"
        echo "Built the KosmicKrisp tarball ${KK_TARBALL_OUT}"
    fi

    sudo rm -rf "${kk_root}"
}

do_checks() {
    find "${DESTDIR}" -type f | while read file ; do
        if /usr/bin/file "${file}" | grep -q "Mach-O" ; then
            if otool -L "${file}" | grep -q "/opt/local" ; then
                die "=== ${file} links against an invalid library ==="
            fi

            if otool -L "${file}" | grep -q "/usr/local" ; then
                die "=== ${file} links against an invalid library ==="
            fi

            if otool -L "${file}" | grep -q "${BUILD_TOOLS_PREFIX_STD}" ; then
                die "=== ${file} links against an invalid library ==="
            fi

            if otool -L "${file}" | grep -q "${BUILD_TOOLS_PREFIX_CMAKE}" ; then
                die "=== ${file} links against an invalid library ==="
            fi

            # Ignore Sparkle since it handles back deployment properly
            [ "${file/Sparkle/}" != "${file}" ] && continue

            # Ignore mesa for now
            [ "${file/swrast_dri.so/}" != "${file}" ] && continue
            [ "${file/libOSMesa/}" != "${file}" ] && continue

            # Ignore sanitizers
            [ "${file/asan/}" != "${file}" ] && continue
            [ "${file/ubsan/}" != "${file}" ] && continue
            [ "${file/tsan/}" != "${file}" ] && continue

            # Ignore libepoll.  It uses clock_gettime / CLOCK_MONOTONIC, which was added in macOS 10.12
            # libepoll is being added to support wayland development, and we'll probably bump the minimum
            # supported version of macOS by the time that actually ships.
            [ "${file/epoll}" != "${file}" ] && continue

            # Ignore _voucher* symbols (mig) and symbols from libc++ and libobjc that the compiler might have added
            if nm -arch x86_64 -m "${file}"  | grep -v "_voucher" | grep -v "darwin_check_fd_set_overflow" | grep -v "_pthread_attr_set_qos_class_np" | grep -v "_pthread_mutexattr" | grep -v "from libc++" | grep -v "from libobjc" | grep -v "_dispatch_once_f" | grep -v "__availability_version_check" | grep -v "from libhvf" | grep -v "from libXplugin" | grep -q "(undefined) weak external" ; then
                die "=== ${file} has a weak link ==="
            fi
        fi
    done
}

do_removals() {
    sudo rm -rf ${DESTDIR}${PREFIX}/include/X11/PM
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/evieproto.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xtrapbits.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xf86rushstr.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xcalibrateproto.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xf86mscstr.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xtrapddmi.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/lgewire.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/Xeviestr.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xtraplib.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/windowswm.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/fontcachstr.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xf86misc.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/fontcache.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xtrapemacros.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/Printstr.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/Print.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/windowswmstr.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xtrapproto.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xf86rush.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xtraplibp.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xcalibratewire.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/xtrapdi.h
    sudo rm -f ${DESTDIR}${PREFIX}/include/X11/extensions/fontcacheP.h
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/trapproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/xcalibrateproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/xproxymngproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/fontcacheproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/evieproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/printproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/xf86rushproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/lg3dproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/windowswmproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/pkgconfig/xf86miscproto.pc
    sudo rm -f ${DESTDIR}${PREFIX}/share/man/man7/Xprint.7

    # I don't see a way to turn this off in mesa/glu
    sudo rm -f ${DESTDIR}${PREFIX}/lib/libGLU.a

    # The Vulkan loader installs a vulkan.framework that nothing uses, and it is not signed with our identity
    sudo rm -rf ${DESTDIR}${PREFIX}/loader

    # Don't ship the demos and test programs
    sudo rm -rf ${DESTDIR}${DEMOS_PREFIX}

    # Don't ship llvm or any other build support
    sudo rm -rf ${DESTDIR}/opt/buildX11*
}

do_strip_sign_dsyms() {
    if [ -d "${PKG_ROOT}" ] ; then
        sudo rm -rf "${PKG_ROOT}"
    fi

    if [ -d "${SYM_ROOT}" ] ; then
        sudo rm -rf "${SYM_ROOT}"
    fi

    sudo ditto "${DESTDIR}" "${PKG_ROOT}"
    sudo mkdir -p "${SYM_ROOT}"

    sudo chown -R root:wheel "${PKG_ROOT}"

    find "${PKG_ROOT}/opt/X11" -type f | while read file ; do
        if /usr/bin/file "${file}" | grep -q "Mach-O" && /usr/bin/file "${file}" | grep -q -v "ar archive" ; then
            sudo dsymutil --out="${SYM_ROOT}"/$(basename "${file}").dSYM "${file}"
            sudo cp "${file}" "${SYM_ROOT}"

            if [ -z "${SANITIZER_CONFIGS}" ] ; then
                sudo "${STRIP}" -S "${file}"
            fi

            # mesa's llvmpipe driver JITs shaders at runtime, so the GL clients we ship need to opt out of
            # the hardened runtime's restriction on writable+executable memory.
            case $(basename "${file}") in
            glxgears|glxinfo)
                CODESIGN_ENTITLEMENTS_OPTS="--preserve-metadata=requirements,flags --entitlements ${BASE_DIR}/llvmpipe-jit-entitlements.plist"
                ;;
            *)
                CODESIGN_ENTITLEMENTS_OPTS="--preserve-metadata=entitlements,requirements,flags"
                ;;
            esac

            sudo codesign -s "${CODESIGN_IDENTITY_APP}" --digest-algorithm=sha256 --force ${CODESIGN_ENTITLEMENTS_OPTS} --identifier "org.xquartz.$(basename "${file}")" --options runtime "${file}"
        fi
    done

    find "${PKG_ROOT}/Applications" -type f | while read file ; do
        if /usr/bin/file "${file}" | grep -q "Mach-O" && /usr/bin/file "${file}" | grep -q -v "ar archive" ; then
            sudo dsymutil --out="${SYM_ROOT}"/$(basename "${file}").dSYM "${file}"
            sudo cp "${file}" "${SYM_ROOT}"

            if [ -z "${SANITIZER_CONFIGS}" ] ; then
                sudo strip -S "${file}"
            fi
        fi
    done

    sudo codesign -s "${CODESIGN_IDENTITY_APP}" --digest-algorithm=sha256 --deep --force --preserve-metadata=identifier,entitlements,requirements,flags --options runtime "${PKG_ROOT}${APPLICATION_PATH}"/XQuartz.app/Contents/Frameworks/Sparkle.framework/Versions/B/Updater.app
    sudo codesign -s "${CODESIGN_IDENTITY_APP}" --digest-algorithm=sha256 --deep --force --preserve-metadata=identifier,entitlements,requirements,flags --options runtime "${PKG_ROOT}${APPLICATION_PATH}"/XQuartz.app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc
    sudo codesign -s "${CODESIGN_IDENTITY_APP}" --digest-algorithm=sha256 --deep --force --preserve-metadata=identifier,entitlements,requirements,flags --options runtime "${PKG_ROOT}${APPLICATION_PATH}"/XQuartz.app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc
    sudo codesign -s "${CODESIGN_IDENTITY_APP}" --digest-algorithm=sha256 --deep --force --preserve-metadata=identifier,entitlements,requirements,flags --options runtime "${PKG_ROOT}${APPLICATION_PATH}"/XQuartz.app/Contents/Frameworks/Sparkle.framework
    sudo codesign -s "${CODESIGN_IDENTITY_APP}" --digest-algorithm=sha256 --deep --force --preserve-metadata=identifier,entitlements,requirements,flags --options runtime --entitlements ${BASE_DIR}/XQuartz-entitlements.plist "${PKG_ROOT}${APPLICATION_PATH}"/XQuartz.app
}

do_sym_tarball() {
    OUTPUT_TARBALL="${BASE_DIR}"/XQuartz-${APPLICATION_VERSION_STRING}.dSYMS.tar.bz2

    cd "${SYM_ROOT}"
    tar cjf "${OUTPUT_TARBALL}" .
    cd "${BASE_DIR}"
}

do_pkg() {
    PKG_CONFIG_ROOT="${BASE_DIR}"/pkg
    PKG_COMPONENT_PLIST="${PKG_CONFIG_ROOT}"/XQuartzComponent.plist
    PKG_REQUIREMENTS_PLIST="${PKG_CONFIG_ROOT}"/XQuartzRequirements.plist
    PKG_DISTRIBUTION_PLIST="${PKG_CONFIG_ROOT}"/XQuartzDistribution.plist

    PKG_OUTPUT="${BASE_DIR}"/XQuartz-${APPLICATION_VERSION_STRING}.pkg

    # Initial configuration created like this and then manually edited:
    # pkgbuild --analyze --root "${DESTDIR}" "${PKG_COMPONENT_PLIST}"

    pkgbuild --sign "${CODESIGN_IDENTITY_PKG}" --scripts "${PKG_CONFIG_ROOT}"/scripts --root "${PKG_ROOT}" --install-location / --component-plist "${PKG_COMPONENT_PLIST}" "${PKG_CONFIG_ROOT}"/XQuartzComponent.pkg

    # Initial configuration created like this and then manually edited:
    # productbuild --synthesize --product "${PKG_REQUIREMENTS_PLIST}" --package "${PKG_CONFIG_ROOT}"/XQuartzComponent.pkg "${PKG_DISTRIBUTION_PLIST}"

    productbuild --sign "${CODESIGN_IDENTITY_PKG}" --distribution "${PKG_DISTRIBUTION_PLIST}" --resources "${PKG_CONFIG_ROOT}"/resources --package-path "${PKG_CONFIG_ROOT}" "${PKG_OUTPUT}"
    rm "${PKG_CONFIG_ROOT}"/XQuartzComponent.pkg
}

do_notarize() {
    PKG="${BASE_DIR}"/XQuartz-${APPLICATION_VERSION_STRING}.pkg

    NOTARYTOOL_USER_FILE="${BASE_DIR}"/pkg/notarytool.user
    NOTARYTOOL_PASS_FILE="${BASE_DIR}"/pkg/notarytool.password

    NOTARYTOOL_APIKEY_FILE="${BASE_DIR}"/pkg/notarytool.apiKey
    NOTARYTOOL_APIISSUER_FILE="${BASE_DIR}"/pkg/notarytool.apiIssuer

    # <rdar://problem/52532145> Latest XQuartz is not notarized
    if [ -f "${NOTARYTOOL_APIKEY_FILE}" -a -f "${NOTARYTOOL_APIISSUER_FILE}" ] ; then
        NOTARYTOOL_AUTH="--key $(cat "${NOTARYTOOL_APIKEY_FILE}") --issuer $(cat "${NOTARYTOOL_APIISSUER_FILE}")"
    elif [ -f "${NOTARYTOOL_USER_FILE}" -a -f "${NOTARYTOOL_PASS_FILE}" ] ; then
        NOTARYTOOL_AUTH="--apple-id $(cat "${NOTARYTOOL_USER_FILE}") --password $(cat "${NOTARYTOOL_PASS_FILE}")"
    fi

    if [ -n "${NOTARYTOOL_AUTH}" ] ; then
        xcrun notarytool submit --wait ${NOTARYTOOL_AUTH} --team-id "${CODESIGN_ASC_PROVIDER}" "${PKG}"
        xcrun stapler staple "${PKG}"

        # Check the disk image with:
        # spctl --assess --type open --context context:primary-signature --verbose "${PKG}"
    fi
}

do_dist() {
    PKG="${BASE_DIR}"/XQuartz-${APPLICATION_VERSION_STRING}.pkg
    SYM_TARBALL="${BASE_DIR}"/XQuartz-${APPLICATION_VERSION_STRING}.dSYMS.tar.bz2

    openssl sha256 "${PKG}" > "${PKG}".sha256sum
    openssl sha512 "${PKG}" > "${PKG}".sha512sum

    openssl sha256 "${SYM_TARBALL}" > "${SYM_TARBALL}".sha256sum
    openssl sha512 "${SYM_TARBALL}" > "${SYM_TARBALL}".sha512sum

    if [ -f "${BASE_DIR}"/pkg/github.user -a -f "${BASE_DIR}"/pkg/github.token ] ; then
        local gh_user="$(cat "${BASE_DIR}"/pkg/github.user)"
        local gh_token="$(cat "${BASE_DIR}"/pkg/github.token)"
        local gh_project=XQuartz
        local gh_repo=XQuartz

        local tag=XQuartz-${APPLICATION_VERSION_STRING}
        local prerelease="false"
        if [ "${tag}" != "${tag/alpha/}" ] || [ "${tag}" != "${tag/beta/}" ] || [ "${tag}" != "${tag/rc/}" ] ; then
            prerelease="true"
        fi

        # https://docs.github.com/en/rest/reference/repos#create-a-release
        git tag -a ${tag} -m ${tag}
        git push -f origin ${tag}
        response=$(curl -i -u ${gh_user}:${gh_token} \
            -d "{ \
                \"tag_name\": \"${tag}\", \
                \"name\": \"${tag}\", \
                \"body\": \"See https://www.xquartz.org/releases/${tag}.html\", \
                \"prerelease\": ${prerelease}, \
                \"draft\": true \
            }" \
            https://api.github.com/repos/${gh_project}/${gh_repo}/releases)

        # Get ID
        eval $(echo "$response" | grep -m 1 "id.:" | grep -w id | tr : = | tr -cd '[[:alnum:]]=')
        if [ -z "$id" ] ; then
            echo "${response}" >&2
            die "Error: Failed to get release id for tag: $tag"
        fi

        local tmpfile=$(mktemp)

        for f in "${PKG}"* "${SYM_TARBALL}"* ; do
            echo "Uploading ${f}"

            GH_ASSET_URL="https://uploads.github.com/repos/${GH_PROJECT}/${GH_REPO}/releases/${id}/assets?name=$(basename ${f})"
            if ! curl -i -u ${gh_user}:${gh_token} \
                    -o ${tmpfile} \
                    --progress-bar \
                    --upload-file ${f} \
                    -H "Content-Type: application/octet-stream" \
                    https://uploads.github.com/repos/${gh_project}/${gh_repo}/releases/${id}/assets?name=$(basename ${f}) ; then
                cat ${tmpfile} >&2
                die "Failed to upload $(basename ${f})."
            fi

            # The response printed by curl has no newline, so add it here
            echo ""
        done

        rm ${tmpfile}

        echo "Visit https://github.com/${gh_project}/${gh_repo}/releases to review / publish the release."
    fi

    if [ -f "${BASE_DIR}"/pkg/sparkle_eddsa_priv.key ] ; then
        ED_SIG_AND_SIZE=$(${BUILD_TOOLS_PREFIX_STD}/bin/sign_update -f "${BASE_DIR}"/pkg/sparkle_eddsa_priv.key "${PKG}")

        echo "      <item>"
        echo "         <sparkle:minimumSystemVersion>${MACOSX_DEPLOYMENT_TARGET}</sparkle:minimumSystemVersion>"
        echo "         <title>XQuartz-${APPLICATION_VERSION_STRING}</title>"
        echo "         <sparkle:releaseNotesLink>https://www.xquartz.org/releases/bare/XQuartz-${APPLICATION_VERSION_STRING}.html</sparkle:releaseNotesLink>"
        echo "         <pubDate>$(date -u +"%a, %d %b %Y %T %Z")</pubDate>"
        echo "         <enclosure url=\"https://github.com/XQuartz/XQuartz/releases/download/XQuartz-${APPLICATION_VERSION_STRING}/XQuartz-${APPLICATION_VERSION_STRING}.pkg\" sparkle:version=\"${APPLICATION_VERSION}\" sparkle:shortVersionString=\"XQuartz-${APPLICATION_VERSION_STRING}\" type=\"application/octet-stream\" ${ED_SIG_AND_SIZE} sparkle:installationType=\"package\" />"
        echo "      </item>"
    fi

    echo "Commits For the release page:"
    cd "${BASE_DIR}"
    git submodule foreach --quiet 'echo "  * ${sm_path/src\//} $(git describe --tags --always) ($sha1)"' | egrep -v '(libXt-flatnamespace|xorg/test)'
}

if [ -d ${BUILD_TOOLS_PREFIX_STD}/share/pkgconfig -o -d ${BUILD_TOOLS_PREFIX_STD}/lib/pkgconfig -o \
     -d ${BUILD_TOOLS_PREFIX_CMAKE}/share/pkgconfig -o -d ${BUILD_TOOLS_PREFIX_CMAKE}/lib/pkgconfig ] ; then
    die "Ensure that these directories don't exist as they can interfere with the build:
${BUILD_TOOLS_PREFIX_STD}/share/pkgconfig
${BUILD_TOOLS_PREFIX_STD}/lib/pkgconfig
${BUILD_TOOLS_PREFIX_CMAKE}/share/pkgconfig
${BUILD_TOOLS_PREFIX_CMAKE}/lib/pkgconfig"
fi

# TODO: Is there a better way to do this?
if [ ! -f submodules.initialized ] ; then
    git submodule init || die "Failed to initialize submodules"
    git submodule update || die "Failed to initialize submodules"
    git submodule foreach git submodule init || die "Failed to initialize submodules"
    git submodule foreach git submodule update || die "Failed to initialize submodules"
    touch submodules.initialized
fi

# Install our base configs and other misc content
# The checkout is owned by the user who ran git, so stage a root:wheel copy to install from.
BASE_STAGE=$(mktemp -d "${TMPDIR:-/tmp}/xquartz-base.XXXXXX") || die "Failed to create staging directory"
sudo ditto "${BASE_DIR}/base" "${BASE_STAGE}" || die "Failed to stage base content"
sudo chown -R root:wheel "${BASE_STAGE}" || die "Failed to set ownership of base content"
sudo ditto "${BASE_STAGE}" "${DESTDIR}" || die "Failed to install base content to DESTDIR"
sudo ditto "${BASE_STAGE}" / || die "Failed to install base content"
sudo rm -rf "${BASE_STAGE}"

if [ -n "${SANITIZER_CONFIGS}" ] ; then
    sudo install -o root -g wheel -m 0755 -d ${DESTDIR}${SANITIZER_LIB_DIR}
    sudo install -o root -g wheel -m 0755 -d ${SANITIZER_LIB_DIR}

    for dylib in ${SANITIZER_LIBS} ; do
        sudo install -o root -g wheel -m 0755 ${SANITIZER_LIB_DIR_SRC}/${dylib} ${DESTDIR}${SANITIZER_LIB_DIR}
        sudo install -o root -g wheel -m 0755 ${SANITIZER_LIB_DIR_SRC}/${dylib} ${SANITIZER_LIB_DIR}
    done
fi

# Build LLVM (arm64/x86_64 only; llvmpipe is not built for the i386 slice, so LLVM isn't needed there)
do_cmake_build src/llvm-project LLVM llvm

# Build Sparkle
if selected src/Sparkle ; then
    cd ${BASE_DIR}/src/Sparkle
    do_patches ${BASE_DIR}/src/Sparkle.patches
    xcodebuild install -configuration Release \
        ARCHS="${ARCHS_EXEC}" \
        DSTROOT="${DESTDIR}.Sparkle" \
        INSTALL_PATH="${APPLICATION_PATH}/XQuartz.app/Contents/Frameworks" \
        DYLIB_INSTALL_NAME_BASE="@executable_path/../Frameworks" \
        MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET}" \
        DEAD_CODE_STRIPPING=NO \
        GCC_GENERATE_DEBUGGING_SYMBOLS=YES

    sudo ditto ${DESTDIR}.Sparkle ${DESTDIR}

    # Handle flattened nibs
    # ditto: //Applications/Utilities/XQuartz.app/Contents/Frameworks/Sparkle.framework/Versions/A/Resources/Base.lproj/SUAutomaticUpdateAlert.nib: Is a directory
    # ditto: //Applications/Utilities/XQuartz.app/Contents/Frameworks/Sparkle.framework/Versions/A/Resources/Base.lproj/SUUpdateAlert.nib: Is a directory
    # ditto: //Applications/Utilities/XQuartz.app/Contents/Frameworks/Sparkle.framework/Versions/A/Resources/Autoupdate.app/Contents/Resources/SUStatus.nib: Is a directory
    # ditto: //Applications/Utilities/XQuartz.app/Contents/Frameworks/Sparkle.framework/Versions/A/Resources/SUStatus.nib: Is a directory
    sudo rm -rf /Applications/Utilities/XQuartz.app/Contents/Frameworks/Sparkle.framework
    sudo ditto ${DESTDIR}.Sparkle /
fi

# Bincompat versions of libpng
do_autotools_build src/libpng/libpng12 LIB_BINCOMPAT_2_7
do_autotools_build src/libpng/libpng14 LIB_BINCOMPAT_2_7
do_autotools_build src/libpng/libpng15 LIB_BINCOMPAT_2_7

# Cleanup earlier libpng if we're installing the latest version
if selected src/libpng/libpng16 ; then
    sudo rm -f {${DESTDIR}${PREFIX},${PREFIX}}/bin/libpng*-config
    sudo rm -f {${DESTDIR}${PREFIX},${PREFIX}}/lib/libpng1?.dylib
    sudo rm -f {${DESTDIR}${PREFIX},${PREFIX}}/lib/libpng12.0.*.dylib
    sudo rm -f {${DESTDIR}${PREFIX},${PREFIX}}/lib/libpng.3.*.0.dylib

    do_autotools_build src/libpng/libpng16 LIB
fi

do_cmake_build src/epoll-shim EXEC

do_meson_build src/freetype2 LIB
do_meson_build src/pixman LIB

do_meson_build src/fontconfig LIB

do_autotools_build src/xorg/util/macros EXEC

do_autotools_build src/xorg/doc/xorg-docs EXEC
do_autotools_build src/xorg/doc/xorg-sgml-doctools EXEC

do_meson_build src/xorg/proto/xorgproto EXEC
do_autotools_build src/xorg/proto/xcbproto EXEC

do_autotools_build src/xorg/util/bdftopcf EXEC
do_meson_build src/xorg/util/lndir EXEC

do_autotools_build src/xorg/font/util LIB

do_autotools_build src/xorg/lib/libxtrans LIB
do_meson_build src/xorg/lib/pthread-stubs LIB

do_meson_build src/xorg/lib/libXau LIB

do_autotools_build src/xorg/lib/libxcb LIB
do_autotools_build src/xorg/lib/libxcb-util LIB
do_autotools_build src/xorg/lib/libxcb-render-util LIB
do_autotools_build src/xorg/lib/libxcb-image LIB
do_autotools_build src/xorg/lib/libxcb-cursor LIB
do_autotools_build src/xorg/lib/libxcb-errors LIB
do_autotools_build src/xorg/lib/libxcb-keysyms LIB
do_autotools_build src/xorg/lib/libxcb-wm LIB

do_autotools_build src/xorg/lib/libXdmcp LIB
do_autotools_build src/xorg/lib/libX11 LIB
do_autotools_build src/xorg/lib/libXext LIB
do_meson_build src/xorg/lib/libAppleWM LIB
do_autotools_build src/xorg/lib/libdmx LIB
do_meson_build src/xorg/lib/libfontenc LIB
do_meson_build src/xorg/lib/libxshmfence LIB
do_autotools_build src/xorg/lib/libFS LIB
do_autotools_build src/xorg/lib/libICE LIB
do_autotools_build src/xorg/lib/libSM LIB

# Bincompat
do_autotools_build src/xorg/lib/libXt-flatnamespace LIB_BINCOMPAT_2_7
do_autotools_build src/xorg/lib/libXt7-stub LIB_BINCOMPAT_2_7
# Both bincompat builds install libXt.6.dylib.  Select libXt-flatnamespace and libXt7-stub together.
if selected src/xorg/lib/libXt7-stub ; then
    sudo install -o root -g wheel -m 0755 -d ${DESTDIR}${PREFIX}/lib/flat_namespace
    sudo mv ${DESTDIR}${PREFIX}/lib/libXt.6.dylib ${DESTDIR}${PREFIX}/lib/flat_namespace
    sudo install -o root -g wheel -m 0755 -d ${PREFIX}/lib/flat_namespace
    sudo mv ${PREFIX}/lib/libXt.6.dylib ${PREFIX}/lib/flat_namespace
fi

do_autotools_build src/xorg/lib/libXt LIB
do_autotools_build src/xorg/lib/libXmu LIB
do_autotools_build src/xorg/lib/libXpm LIB

# Bincompat
do_autotools_build src/xorg/lib/libXaw8 LIB_BINCOMPAT_2_7

do_autotools_build src/xorg/lib/libXaw LIB
do_autotools_build src/xorg/lib/libXaw3d LIB
do_meson_build src/xorg/lib/libXfixes LIB
do_meson_build src/xorg/lib/libXcomposite LIB
do_meson_build src/xorg/lib/libXrender LIB
do_meson_build src/xorg/lib/libXdamage LIB
do_meson_build src/xorg/lib/libXcursor LIB
do_autotools_build src/xorg/lib/libXfont LIB
do_autotools_build src/xorg/lib/libXfont2 LIB
do_meson_build src/xorg/lib/libXxf86vm LIB
do_meson_build src/xorg/lib/libXft LIB
do_autotools_build src/xorg/lib/libXi LIB
do_meson_build src/xorg/lib/libXinerama LIB
do_meson_build src/xorg/lib/libxkbfile LIB
do_meson_build src/xorg/lib/libXrandr LIB
do_meson_build src/xorg/lib/libXpresent LIB
do_meson_build src/xorg/lib/libXres LIB
do_meson_build src/xorg/lib/libXScrnSaver LIB
do_autotools_build src/xorg/lib/libXtst LIB
do_meson_build src/xorg/lib/libXv LIB
do_meson_build src/xorg/lib/libXvMC LIB
do_meson_build src/xorg/lib/libxcvt LIB

# Bincompat
do_autotools_build src/xorg/lib/libxkbui LIB_BINCOMPAT_2_7
do_autotools_build src/xorg/lib/libXp LIB_BINCOMPAT_2_7
do_autotools_build src/xorg/lib/libXevie LIB_BINCOMPAT_2_7
do_autotools_build src/xorg/lib/libXfontcache LIB_BINCOMPAT_2_7
do_autotools_build src/xorg/lib/libXTrap LIB_BINCOMPAT_2_7
do_autotools_build src/xorg/lib/libXxf86misc LIB_BINCOMPAT_2_7

do_meson_build src/xorg/data/bitmaps EXEC

do_meson_build src/xorg/app/appres EXEC
do_meson_build src/xorg/app/bitmap EXEC
do_meson_build src/xorg/app/editres EXEC
do_meson_build src/xorg/app/fonttosfnt EXEC
do_meson_build src/xorg/app/fslsfonts EXEC
do_meson_build src/xorg/app/fstobdf EXEC
do_meson_build src/xorg/app/iceauth EXEC
do_meson_build src/xorg/app/ico EXEC
do_meson_build src/xorg/app/listres EXEC
do_autotools_build src/xorg/app/luit EXEC
do_meson_build src/xorg/app/mkfontscale EXEC
do_meson_build src/xorg/app/oclock EXEC
do_meson_build src/xorg/app/quartz-wm EXEC
do_meson_build src/xorg/app/rgb EXEC
do_meson_build src/xorg/app/sessreg EXEC
do_meson_build src/xorg/app/setxkbmap EXEC
do_meson_build src/xorg/app/showfont EXEC
do_meson_build src/xorg/app/smproxy EXEC
do_meson_build src/xorg/app/twm EXEC
do_meson_build src/xorg/app/viewres EXEC
do_meson_build src/xorg/app/xauth EXEC
do_meson_build src/xorg/app/xbacklight EXEC
do_meson_build src/xorg/app/xcalc EXEC
do_meson_build src/xorg/app/xclipboard EXEC
do_meson_build src/xorg/app/xclock EXEC
do_meson_build src/xorg/app/xcmsdb EXEC
do_meson_build src/xorg/app/xcompmgr EXEC
do_meson_build src/xorg/app/xconsole EXEC
do_meson_build src/xorg/app/xcursorgen EXEC
do_meson_build src/xorg/app/xditview EXEC
do_meson_build src/xorg/app/xdm EXEC
do_meson_build src/xorg/app/xdpyinfo EXEC
do_meson_build src/xorg/app/xedit EXEC
do_meson_build src/xorg/app/xev EXEC
do_meson_build src/xorg/app/xeyes EXEC
do_meson_build src/xorg/app/xfd EXEC
do_meson_build src/xorg/app/xfontsel EXEC
do_autotools_build src/xorg/app/xfs EXEC
do_meson_build src/xorg/app/xfsinfo EXEC
do_meson_build src/xorg/app/xgamma EXEC
do_meson_build src/xorg/app/xgc EXEC
do_meson_build src/xorg/app/xhost EXEC
do_meson_build src/xorg/app/xinit EXEC
do_meson_build src/xorg/app/xinput EXEC
do_meson_build src/xorg/app/xkbcomp EXEC
do_meson_build src/xorg/app/xkbevd EXEC
do_meson_build src/xorg/app/xkbprint EXEC
do_meson_build src/xorg/app/xkbutils EXEC
do_meson_build src/xorg/app/xkill EXEC
do_meson_build src/xorg/app/xload EXEC
do_meson_build src/xorg/app/xlogo EXEC
do_meson_build src/xorg/app/xlsatoms EXEC
do_meson_build src/xorg/app/xlsclients EXEC
do_meson_build src/xorg/app/xlsfonts EXEC
do_meson_build src/xorg/app/xmag EXEC
do_autotools_build src/xorg/app/xman EXEC
do_meson_build src/xorg/app/xmessage EXEC
do_autotools_build src/xorg/app/xmh EXEC
do_meson_build src/xorg/app/xmodmap EXEC
do_autotools_build src/xorg/app/xmore EXEC
do_meson_build src/xorg/app/xpr EXEC
do_meson_build src/xorg/app/xprop EXEC
do_meson_build src/xorg/app/xrandr EXEC
do_meson_build src/xorg/app/xrdb EXEC
do_meson_build src/xorg/app/xrefresh EXEC
do_meson_build src/xorg/app/xscope EXEC
do_meson_build src/xorg/app/xset EXEC
do_meson_build src/xorg/app/xsetroot EXEC
do_autotools_build src/xorg/app/xsm EXEC
do_meson_build src/xorg/app/xstdcmap EXEC
do_meson_build src/xorg/app/xvinfo EXEC
do_meson_build src/xorg/app/xwd EXEC
do_meson_build src/xorg/app/xwininfo EXEC
do_meson_build src/xorg/app/xwud EXEC

do_autotools_build src/xterm EXEC

do_autotools_build src/xorg/data/cursors LIB

do_meson_build src/xorg/font/encodings LIB
do_autotools_build src/xorg/font/adobe-100dpi LIB
do_autotools_build src/xorg/font/adobe-75dpi LIB
do_autotools_build src/xorg/font/adobe-utopia-100dpi LIB
do_autotools_build src/xorg/font/adobe-utopia-75dpi LIB
do_autotools_build src/xorg/font/adobe-utopia-type1 LIB
do_meson_build src/xorg/font/alias LIB
do_autotools_build src/xorg/font/arabic-misc LIB
do_autotools_build src/xorg/font/bh-100dpi LIB
do_autotools_build src/xorg/font/bh-75dpi LIB
do_autotools_build src/xorg/font/bh-lucidatypewriter-100dpi LIB
do_autotools_build src/xorg/font/bh-lucidatypewriter-75dpi LIB
do_autotools_build src/xorg/font/bh-ttf LIB
do_autotools_build src/xorg/font/bh-type1 LIB
do_autotools_build src/xorg/font/bitstream-100dpi LIB
do_autotools_build src/xorg/font/bitstream-75dpi LIB
do_autotools_build src/xorg/font/bitstream-speedo LIB
do_autotools_build src/xorg/font/bitstream-type1 LIB
do_autotools_build src/xorg/font/cronyx-cyrillic LIB
do_autotools_build src/xorg/font/cursor-misc LIB
do_autotools_build src/xorg/font/daewoo-misc LIB
do_autotools_build src/xorg/font/dec-misc LIB
do_autotools_build src/xorg/font/ibm-type1 LIB
do_autotools_build src/xorg/font/isas-misc LIB
do_autotools_build src/xorg/font/jis-misc LIB
do_autotools_build src/xorg/font/micro-misc LIB
do_autotools_build src/xorg/font/misc-cyrillic LIB
do_autotools_build src/xorg/font/misc-ethiopic LIB
do_autotools_build src/xorg/font/misc-meltho LIB
do_autotools_build src/xorg/font/misc-misc LIB
do_autotools_build src/xorg/font/mutt-misc LIB
do_autotools_build src/xorg/font/schumacher-misc LIB
do_autotools_build src/xorg/font/screen-cyrillic LIB
do_autotools_build src/xorg/font/sony-misc LIB
do_autotools_build src/xorg/font/sun-misc LIB
do_autotools_build src/xorg/font/winitzki-cyrillic LIB
do_autotools_build src/xorg/font/xfree86-type1 LIB

do_meson_build src/wayland EXEC
do_meson_build src/wayland-protocols EXEC

# The Vulkan loader that zink dlopen()s at runtime, installed in ${PREFIX}/lib.  Vulkan ICD manifests go in
# ${PREFIX}/share/vulkan/icd.d.  Everything is signed with the same identity as the rest of ${PREFIX}, since the
# hardened clients we ship (glxinfo, glxgears) require library validation to pass.  The headers are build support
# only and are installed in their own prefix, which do_removals() drops from the package.
do_cmake_build src/vulkan/Vulkan-Headers VULKAN
do_cmake_build src/vulkan/Vulkan-Loader VULKAN

# Mesa needs glslangValidator at build time for lavapipe (-Dvulkan-drivers=swrast).  Enable this when we add
# lavapipe/swrast support.
#do_cmake_build src/vulkan/glslang VULKAN

# Libraries that Mesa links into its precompiled shader compilers for KosmicKrisp.  They are build support only and
# install into their own prefix, which do_removals() drops from the package.
if [ "${SKIP_KK}" != "YES" -a -z "${KK_TARBALL_IN}" ] ; then
    do_cmake_build src/vulkan/SPIRV-Tools KOSMICKRISP
    do_cmake_build src/vulkan/SPIRV-LLVM-Translator KOSMICKRISP
fi

do_meson_build src/mesa/mesa LIB

# The KosmicKrisp Vulkan driver is a separate arm64-only build of Mesa, because it needs the macOS 26 deployment target
# and SDK.  Zink finds it through the ICD manifest in ${PREFIX}/share/vulkan/icd.d.
do_kosmickrisp
do_meson_build src/mesa/glu LIB
do_cmake_build src/freeglut LIB

do_meson_build src/cairo LIB

do_meson_build src/xkeyboard-config LIB

do_meson_build src/xorg/xwayland EXEC

do_meson_build src/xorg/xserver EXEC
do_autotools_build src/xorg/driver/xf86-input-void EXEC
do_autotools_build src/xorg/driver/xf86-video-dummy EXEC
do_autotools_build src/xorg/driver/xf86-video-nested EXEC

do_meson_build src/xquartz/xserver EXEC

# We want X to be Xquartz by default
if selected src/xquartz/xserver ; then
    sudo rm -f ${DESTDIR}${PREFIX}/bin/X
    sudo ln -s Xquartz ${DESTDIR}${PREFIX}/bin/X
    sudo rm -f ${PREFIX}/bin/X
    sudo ln -s Xquartz ${PREFIX}/bin/X
fi

do_meson_build src/XQuartzInit EXEC

# Test programs.  These install into ${DEMOS_PREFIX} and are not shipped.
do_meson_build src/xorg/app/xdriinfo EXEC "" ${DEMOS_PREFIX}
do_meson_build src/xorg/test/rendercheck EXEC "" ${DEMOS_PREFIX}
do_autotools_build src/xorg/test/x11perf EXEC ${DEMOS_PREFIX}
#do_autotools_build src/xorg/test/xhiv EXEC ${DEMOS_PREFIX}
#do_autotools_build src/xorg/test/xorg-gtest EXEC ${DEMOS_PREFIX}
#do_meson_build src/xorg/test/xorg-integration-tests EXEC ${DEMOS_PREFIX}
do_meson_build src/xorg/test/xts EXEC "" ${DEMOS_PREFIX}
do_meson_build src/xorg/test/xtsttopng EXEC "" ${DEMOS_PREFIX}
do_meson_build src/mesa/demos EXEC "" ${DEMOS_PREFIX}

# glxinfo and glxgears ship in ${PREFIX}/bin.  The rest of the demos stay in ${DEMOS_PREFIX}.
if selected src/mesa/demos ; then
    for prog in glxinfo glxgears ; do
        sudo install -o root -g wheel -m 0755 -d ${DESTDIR}${PREFIX}/bin
        sudo install -o root -g wheel -m 0755 ${DESTDIR}${DEMOS_PREFIX}/bin/${prog} ${DESTDIR}${PREFIX}/bin
        sudo install -o root -g wheel -m 0755 -d ${PREFIX}/bin
        sudo install -o root -g wheel -m 0755 ${DESTDIR}${DEMOS_PREFIX}/bin/${prog} ${PREFIX}/bin
    done
fi

do_removals

do_checks

if [ "${SHIP}" != "YES" ] ; then
    set +x
    echo "Stopping before strip and signing, because --ship was not given."
    exit 0
fi

do_strip_sign_dsyms
do_sym_tarball
do_pkg

set +x

do_notarize

do_dist
