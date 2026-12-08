#!/bin/bash

# Distros that have been tested:
#   - Debian 11, 12
#   - Ubuntu 22.04, 24.04
#   - RHEL 8.10, 9.4
#   - Fedora 39, 40
#   - Rocky 9.4


declare -ar common_dependencies=(
    "wget"
    "tar"
    "git"
    "make"
    "gcc"
    "flex"
    "bison"
    "gcc-aarch64-linux-gnu"
    "cpio"
    "file"
    "rsync"
    "patch"
    "unzip"
    "bzip2"
    "findutils"
    # Buildroot's own host check (support/dependencies) refuses to run
    # without bc, even for "make source".
    "bc"
    "autoconf"
    "automake"
    "libtool"
)

declare -ar deb_dependencies=(
    "libelf-dev"
    "xz-utils"
    "g++"
    "libncurses-dev"
    "autopoint"
)

declare -ar rhel_dependencies=(
    "elfutils-libelf-devel"
    "perl"
    "xz"
    "gcc-c++"
    "ncurses-devel"
    "gettext-devel"
)


function __epel_repo_message() {
    echo ""
    echo "Please add the EPEL repository to your system."
    echo "The EPEL repository is needed to install the following dependencies: gcc-aarch64-linux-gnu"
    echo ""
}


# Packages only a compile needs. --fs-download-only fetches source tarballs
# and compiles nothing, so it does not check or install these. On a CI runner,
# the apt install of these has taken 20 minutes on a slow mirror (fos#262).
# g++ / gcc-c++ is not on this list: Buildroot's host check warns without a
# C++ compiler even for "make source". A new compile-only package goes in its
# distro array above and here.
declare -ar build_only_dependencies=(
    "gcc-aarch64-linux-gnu"
    "flex"
    "bison"
    "autoconf"
    "automake"
    "libtool"
    "libelf-dev"
    "libncurses-dev"
    "autopoint"
    "elfutils-libelf-devel"
    "ncurses-devel"
    "gettext-devel"
)


# $1: "download" for --fs-download-only, which skips build_only_dependencies.
function checkDependencies() {
    local mode=${1:-build}
    local running_os
    running_os=$(grep "^ID=" /etc/os-release | cut -d'=' -f2 | tr -d '"')
    package_manager=""
    package_refresh=""

    case $running_os in
        "debian" | "ubuntu")
            dependencies=("${common_dependencies[@]}" "${deb_dependencies[@]}")
            package_manager="sudo apt install -y"
            # A fresh CI runner can carry a package index older than its
            # mirrors, so "apt install" asks for files that are gone (404).
            package_refresh="sudo apt-get update"
            pkginstalled() {
                dpkg -s "$1" 2> /dev/null | grep -q "^Status:.*ok installed"
            }
            ;;
        "rhel" | "rocky" | "fedora")
            dependencies=("${common_dependencies[@]}" "${rhel_dependencies[@]}")
            package_manager="sudo dnf install -y"
            pkginstalled() {
                rpm -q --whatprovides "$1" > /dev/null 2>&1
            }
            # EPEL is only for gcc-aarch64-linux-gnu, which download mode skips.
            if [[ $mode != download && ( $running_os == "rhel" || $running_os == "rocky" ) ]]; then
                __epel_repo_message
            fi
            ;;
        *)
            echo "Untested OS: $running_os"
            echo "Exiting now."
            exit 1
            ;;
    esac

    if [[ $mode == download ]]; then
        local keep=() package skip
        for package in "${dependencies[@]}"; do
            for skip in "${build_only_dependencies[@]}"; do
                [[ $package == "$skip" ]] && continue 2
            done
            keep+=("$package")
        done
        dependencies=("${keep[@]}")
    fi

    missing_packages=""
    for package in "${dependencies[@]}"; do
        if ! pkginstalled "${package}"; then
            missing_packages="${missing_packages} ${package}"
        fi
    done

    if [[ $missing_packages != "" ]]; then
        echo "The following dependencies are missing:${missing_packages}"
    fi
}


function installDependencies() {
    local install_dep=$1

    if [[ $install_dep != "y" && -n $missing_packages ]]; then
        echo "Exiting now, please install the packages manually or add the -i or --install-dep flag to install them automatically."
        exit 1
    fi

    if [[ -n $missing_packages ]]; then
        echo "Atempting to install missing dependencies..."
        local log rc
        log=$(mktemp)
        if [[ $GITHUB_ACTIONS == true ]]; then
            # In CI, show the package manager's output live. The job log
            # timestamps each line, so a slow mirror or repository is named
            # instead of looking like a hang (fos#262).
            [[ -n $package_refresh ]] && $package_refresh 2>&1 | tee "$log"
            $package_manager "${dependencies[@]}" 2>&1 | tee -a "$log"
            rc=${PIPESTATUS[0]}
        else
            [[ -n $package_refresh ]] && $package_refresh > "$log" 2>&1
            $package_manager "${dependencies[@]}" >> "$log" 2>&1
            rc=$?
        fi
        if [[ $rc -ne 0 ]]; then
            # Show why. The output used to go to /dev/null, so a CI failure
            # said only that the install failed.
            tail -n 20 "$log"
            rm -f "$log"
            echo "Failed to install dependencies, please install the packages manually. Exiting now."
            exit 1
        fi
        rm -f "$log"
    fi
}
