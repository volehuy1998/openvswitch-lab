# Lab 01: Building and installing the Open vSwitch userspace from source

## What this lab is about

Open vSwitch is a software switch. On a Cisco platform you are used to a clean
split between the control plane (the supervisor engine that holds your running
configuration, runs the routing protocols, and decides what the box should do)
and the data plane (the line-card ASICs that actually move frames at wire
speed). Open vSwitch has the exact same split, but both halves are software:

- The userspace half is the control plane. It is a set of programs that run as
  ordinary Linux processes. The most important two are `ovsdb-server`, which
  holds the switch configuration in a small database, and `ovs-vswitchd`, which
  reads that configuration, speaks the OpenFlow protocol, and decides how
  packets should be forwarded.
- The kernel half is the data plane, also called the datapath. It is a Linux
  kernel module named `openvswitch.ko` that forwards packets at kernel speed
  based on decisions handed down by `ovs-vswitchd`.

This lab builds and installs only the userspace half, from the source code, on
this machine. The kernel half is covered in Lab 02. The reason we start with
userspace is that every later lab in this curriculum needs a working
`ovs-vsctl` and a running `ovs-vswitchd` before it can create a single bridge.
Userspace is the foundation.

By the end of this lab you will have compiled Open vSwitch 2.17.9 from the
source tree at `/home/engineer/ovs`, installed it into the system
directories, started both daemons, created your first bridge, watched that
bridge appear as a real device in the Linux kernel, and torn everything back
down to a clean state.

## Prerequisites and starting assumptions

This lab assumes the OVS source tree is present at `/home/engineer/ovs`,
checked out to the release tag `v2.17.9`. It assumes you have `sudo` rights,
because installing into system directories and starting daemons require root.
It assumes nothing else: in particular it does not assume a compiler is
installed, and Experiment 1 installs one.

Source citations point into the OVS source tree checked out at tag `v2.17.9`, at `/home/engineer/ovs`. Each one names the function, structure, macro, or schema column it refers to, followed by the file that holds it, so you can find it with `grep -n` regardless of which version you have checked out.

## Baseline evidence: prove the starting state

Before creating or building anything, capture the starting state of the
machine. This is a discipline worth keeping for every lab: if teardown later
fails, this baseline is what tells you what "clean" looked like. Run the three
commands that show network namespaces, the Open vSwitch configuration, and any
Open vSwitch kernel devices.

```bash
$ ip netns list
$ ovs-vsctl show
/bin/bash: line 25: ovs-vsctl: command not found
$ ip link show type openvswitch
```

Read these three results carefully, because each one tells you something:

- `ip netns list` printed nothing. There are no network namespaces on this
  machine. We are not using namespaces in this lab, but later labs will, and
  this proves we start with none.
- `ovs-vsctl show` failed with `command not found`. This is the expected and
  important result. The Open vSwitch userspace is not installed yet. There is
  no `ovs-vsctl` program anywhere on the system path. That is exactly the
  situation this lab fixes.
- `ip link show type openvswitch` printed nothing. There are no Open vSwitch
  network devices in the kernel. No bridges, no datapath device. The kernel is
  untouched by Open vSwitch.

Now confirm two facts about the kernel side that matter later. First, the
running kernel version:

```bash
$ uname -r
5.15.0-181-generic
```

Second, whether the Open vSwitch kernel module is currently loaded:

```bash
$ lsmod | grep openvswitch
```

This printed nothing, which means the module is not loaded right now. It is
present on disk (the kernel package ships it), but nothing has inserted it into
the running kernel yet. We will see it get loaded automatically in Experiment
10 when the daemons start. For now, the key point is that the entire Open
vSwitch userspace is absent and the kernel is idle. This is a genuinely bare
starting point.

## Experiment 1: install the build toolchain

A Cisco engineer never compiles IOS. The image arrives prebuilt from the
vendor. Open vSwitch is different: it is open source, and one completely normal
way to get it is to compile it yourself from the source tree. To compile any C
program you need a compiler and the surrounding build tools, and this machine
has none of them yet.

The Open vSwitch installation documentation lists exactly what is required. For
the userspace programs, the build requirements are stated in the "Build
Requirements" section of `Documentation/intro/install/general.rst`: GNU make, a
C compiler such as GCC, and Python 3. Two optional but recommended libraries are
listed just below: libssl from OpenSSL (used for encrypted connections to an
OpenFlow controller) and libcap-ng (used so the daemons can drop root
privileges). There is one more requirement that applies specifically to us. Our
source is a Git checkout, not an unpacked release tarball, and the same section
states that a Git tree additionally needs Autoconf, Automake, and libtool,
because a Git tree does not ship the generated `configure` script that a tarball
would.

Install all of that in one command. Each package maps to a requirement:
`build-essential` brings GCC and GNU make, `autoconf automake libtool` are the
Git-tree autotools, `pkg-config` lets the build locate installed libraries,
`libssl-dev` and `libcap-ng-dev` are the development headers for the two
recommended libraries.

```bash
$ sudo apt-get update
Hit:1 http://vn.archive.ubuntu.com/ubuntu jammy InRelease
Get:2 http://vn.archive.ubuntu.com/ubuntu jammy-updates InRelease [128 kB]
Hit:3 http://vn.archive.ubuntu.com/ubuntu jammy-backports InRelease
Get:4 http://vn.archive.ubuntu.com/ubuntu jammy-security InRelease [129 kB]
Fetched 257 kB in 0s (794 kB/s)
Reading package lists...
```

```bash
$ sudo DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential autoconf automake libtool pkg-config libssl-dev libcap-ng-dev
```

The install pulls in a long dependency chain (the C compiler `gcc-11`, the C++
compiler `g++-11`, the C library headers `libc6-dev`, and the autotools). The
final lines of the package setup were:

```
Setting up libtsan0:amd64 (11.4.0-1ubuntu1~22.04.3) ...
Setting up libjpeg8:amd64 (8c-2ubuntu10) ...
Setting up automake (1:1.16.5-1.3) ...
update-alternatives: using /usr/bin/automake-1.16 to provide /usr/bin/automake (automake) in auto mode
Setting up cpp-11 (11.4.0-1ubuntu1~22.04.3) ...
Setting up fontconfig-config (2.13.1-4.2ubuntu5) ...
Setting up dpkg-dev (1.21.1ubuntu2.6) ...
Setting up libltdl-dev:amd64 (2.4.6-15build2) ...
Setting up pkg-config (0.29.2-1ubuntu3) ...
Setting up libgcc-11-dev:amd64 (11.4.0-1ubuntu1~22.04.3) ...
Setting up gcc-11 (11.4.0-1ubuntu1~22.04.3) ...
Setting up cpp (4:11.2.0-1ubuntu1) ...
Setting up libc6-dev:amd64 (2.35-0ubuntu3.13) ...
Setting up libtiff5:amd64 (4.3.0-6ubuntu0.13) ...
Setting up libfontconfig1:amd64 (2.13.1-4.2ubuntu5) ...
Setting up libtool (2.4.6-15build2) ...
Setting up gcc (4:11.2.0-1ubuntu1) ...
Setting up libgd3:amd64 (2.3.0-2ubuntu2.3) ...
Setting up libstdc++-11-dev:amd64 (11.4.0-1ubuntu1~22.04.3) ...
Setting up libc-devtools (2.35-0ubuntu3.13) ...
Setting up g++-11 (11.4.0-1ubuntu1~22.04.3) ...
Setting up g++ (4:11.2.0-1ubuntu1) ...
update-alternatives: using /usr/bin/g++ to provide /usr/bin/c++ (c++) in auto mode
Setting up build-essential (12.9ubuntu3) ...
Processing triggers for libc-bin (2.35-0ubuntu3.13) ...
Processing triggers for man-db (2.10.2-1) ...
Processing triggers for install-info (6.8-4build1) ...
```

Confirm the tools you now have. Note that Python 3 was already present before
this install; it is part of the base system here.

```bash
$ gcc --version
gcc (Ubuntu 11.4.0-1ubuntu1~22.04.3) 11.4.0
Copyright (C) 2021 Free Software Foundation, Inc.
This is free software; see the source for copying conditions.  There is NO
warranty; not even for MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
```

```bash
$ make --version
GNU Make 4.3
Built for x86_64-pc-linux-gnu
Copyright (C) 1988-2020 Free Software Foundation, Inc.
License GPLv3+: GNU GPL version 3 or later <http://gnu.org/licenses/gpl.html>
This is free software: you are free to change and redistribute it.
There is NO WARRANTY, to the extent permitted by law.
```

```bash
$ autoconf --version
autoconf (GNU Autoconf) 2.71
Copyright (C) 2021 Free Software Foundation, Inc.
License GPLv3+/Autoconf: GNU GPL version 3 or later
<https://gnu.org/licenses/gpl.html>, <https://gnu.org/licenses/exceptions.html>
This is free software: you are free to change and redistribute it.
There is NO WARRANTY, to the extent permitted by law.

Written by David J. MacKenzie and Akim Demaille.
```

```bash
$ automake --version
automake (GNU automake) 1.16.5
Copyright (C) 2021 Free Software Foundation, Inc.
License GPLv2+: GNU GPL version 2 or later <https://gnu.org/licenses/gpl-2.0.html>
This is free software: you are free to change and redistribute it.
There is NO WARRANTY, to the extent permitted by law.

Written by Tom Tromey <tromey@redhat.com>
       and Alexandre Duret-Lutz <adl@gnu.org>.
```

```bash
$ pkg-config --version
0.29.2
```

```bash
$ python3 --version
Python 3.10.12
```

One subtlety to know about libtool on Ubuntu. The autotools step does not run
the command literally named `libtool`. It runs a helper named `libtoolize`,
which is what the `libtool` package installs onto the path. Confirm it and the
two other autotools helpers that the bootstrap step will call:

```bash
$ libtoolize --version
libtoolize (GNU libtool) 2.4.6
Written by Gary V. Vaughan <gary@gnu.org>, 2003

Copyright (C) 2015 Free Software Foundation, Inc.
This is free software; see the source for copying conditions.  There is NO
warranty; not even for MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
```

```bash
$ command -v libtoolize
/usr/bin/libtoolize
$ command -v aclocal
/usr/bin/aclocal
$ command -v autoreconf
/usr/bin/autoreconf
```

GCC 11.4.0 satisfies the "GCC 4.6 or later" requirement, GNU Make 4.3 satisfies
"GNU make", Python 3.10.12 satisfies "Python 3.4 or later", and libtool 2.4.6
satisfies "libtool version 2.4 or later". The machine is now ready to build.

## Experiment 2: locate the version string in the source

Before building, find where the version number comes from, so that when a
program later prints `2.17.9` you know exactly which line of source produced it.
The version is defined once, by the `AC_INIT` call in the autoconf input file
`configure.ac`:

```
AC_INIT(openvswitch, 2.17.9, bugs@openvswitch.org)
```

That single `AC_INIT` call sets the package name and the version. During the
build, that version is substituted into a generated C header. The template for
that header is `include/openvswitch/version.h.in`, and its `OVS_PACKAGE_STRING`
define reads:

```
#define OVS_PACKAGE_STRING  "@PACKAGE_STRING@"
```

The `@PACKAGE_STRING@` is a placeholder. The build machinery replaces it with
the real version. We will watch that substitution happen in Experiment 5. The
takeaway for now is that there is one source of truth for the version, and
everything that prints a version traces back to it.

## Experiment 3: bootstrap the build with boot.sh

Our source is a Git checkout, and a Git checkout does not contain a `configure`
script. Confirm that:

```bash
$ ls -la configure
ls: cannot access 'configure': No such file or directory
```

There is no `configure`. To create it we run the bootstrap script. It is tiny;
look at it first so there is no mystery:

```bash
$ cat boot.sh
#! /bin/sh
autoreconf --install --force
```

The whole script (`boot.sh`) is a single call to `autoreconf`. That is
the GNU autotools driver. It reads `configure.ac` and the various `Makefile.am`
files throughout the tree, and from them it generates the `configure` script,
the `Makefile.in` templates, and a configuration header template. The
`--install` flag copies in helper scripts that autotools needs, and `--force`
regenerates everything even if it looks current. Run it:

```bash
$ ./boot.sh
libtoolize: putting auxiliary files in AC_CONFIG_AUX_DIR, 'build-aux'.
libtoolize: copying file 'build-aux/ltmain.sh'
libtoolize: putting macros in AC_CONFIG_MACRO_DIRS, 'm4'.
libtoolize: copying file 'm4/libtool.m4'
libtoolize: copying file 'm4/ltoptions.m4'
libtoolize: copying file 'm4/ltsugar.m4'
libtoolize: copying file 'm4/ltversion.m4'
libtoolize: copying file 'm4/lt~obsolete.m4'
configure.ac:197: warning: The macro `AC_ERROR' is obsolete.
configure.ac:197: You should run autoupdate.
./lib/autoconf/oldnames.m4:34: AC_ERROR is expanded from...
acinclude.m4:119: OVS_CHECK_LINUX is expanded from...
configure.ac:197: the top level
configure.ac:27: installing 'build-aux/compile'
configure.ac:43: installing 'build-aux/config.guess'
configure.ac:43: installing 'build-aux/config.sub'
configure.ac:22: installing 'build-aux/install-sh'
configure.ac:22: installing 'build-aux/missing'
Makefile.am: installing 'build-aux/depcomp'
```

Two things in this output are worth understanding. First, the lines beginning
`libtoolize:` are exactly why the `libtool` package was a requirement. The
bootstrap calls `libtoolize` to install the libtool macros into the tree.
Second, there is a warning about an obsolete macro `AC_ERROR`, reached through
the `OVS_CHECK_LINUX` call in `configure.ac` and expanded by the
`AC_DEFUN([OVS_CHECK_LINUX], [` definition in `acinclude.m4`. This
is harmless here, but make a mental note of `OVS_CHECK_LINUX`: that is the macro
that decides whether a kernel is supported, and it is the centerpiece of Lab 02.

Now confirm the bootstrap produced `configure`:

```bash
$ ls -la configure
-rwxrwxr-x 1 engineer engineer 1087674 Jun 25 12:36 configure
```

The file now exists. The leading `-rwxrwxr-x` shows it is executable, and it is
over a megabyte of generated shell script. Compare this to the start of the
experiment, where the same `ls -la configure` reported `No such file or
directory`. The autotools have done their job.

## Experiment 4: configure the build

`configure` is the script that inspects your machine, finds the compiler and
the optional libraries, and writes out the real `Makefile`. Run it with three
options that lay the installation out the way a distribution package would,
exactly as documented in the "Configuring" section of
`Documentation/intro/install/general.rst`:

```bash
$ ./configure --prefix=/usr --localstatedir=/var --sysconfdir=/etc
```

The meaning of the three options:

- `--prefix=/usr` installs programs under `/usr` (so `/usr/bin` and `/usr/sbin`)
  rather than the default `/usr/local`.
- `--localstatedir=/var` puts runtime state under `/var`.
- `--sysconfdir=/etc` puts configuration, including the database, under `/etc`.

The `configure` run prints hundreds of lines as it probes the compiler for
every warning flag it supports. The lines that matter for this lab are the ones
where it detects the optional libraries. These four lines appeared in the
output:

```
checking whether compiling and linking against OpenSSL works... yes
checking for capng_clear in -lcap-ng... yes
checking for Python 3 (version 3.4 or later)... /usr/bin/python3
checking for ub_ctx_create in -lunbound... no
```

Each of these maps to a specific detection macro in the source:

- `OpenSSL works... yes` comes from the macro `OVS_CHECK_OPENSSL`, defined in
  `m4/openvswitch.m4`. Because we installed `libssl-dev`, OpenSSL was
  found, and Open vSwitch will build with support for encrypted controller
  connections.
- `capng_clear in -lcap-ng... yes` comes from `OVS_CHECK_LIBCAPNG`, defined in
  the same file. Because we installed `libcap-ng-dev`, the
  daemons will be able to drop root privileges.
- `Python 3 ... /usr/bin/python3` comes from `OVS_CHECK_PYTHON3`, also in
  `m4/openvswitch.m4`. Python is found at `/usr/bin/python3`. As you
  will see in Experiment 6, Python is not optional for the build.
- `ub_ctx_create in -lunbound... no` is the unbound DNS library. We did not
  install it, so it was not found. This is fine. Unbound is optional and only
  matters if you want to name OpenFlow or database remotes by DNS name instead
  of by IP address.

The run ended by writing out the makefiles and headers:

```
config.status: creating Makefile
config.status: creating datapath/Makefile
config.status: creating datapath/linux/Kbuild
config.status: creating datapath/linux/Makefile
config.status: creating datapath/linux/Makefile.main
config.status: creating tests/atlocal
config.status: creating lib/libopenvswitch.pc
config.status: creating lib/libsflow.pc
config.status: creating ofproto/libofproto.pc
config.status: creating ovsdb/libovsdb.pc
config.status: creating include/openvswitch/version.h
config.status: creating config.h
```

Notice the line `creating include/openvswitch/version.h`. That is the version
header being generated from the template we read in Experiment 2.

## Experiment 5: read the generated version header

Now that `configure` has run, the version header exists as a real file with the
placeholder filled in. Read it and find the lines that were placeholders
before:

```bash
$ cat include/openvswitch/version.h
/*
 * Copyright (c) 2014 Nicira, Inc.
 * Copyright (c) 2014 Cisco Systems, Inc.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at:
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

#ifndef OPENVSWITCH_VERSION_H
#define OPENVSWITCH_VERSION_H 1

#define OVS_PACKAGE_STRING  "openvswitch 2.17.9"
#define OVS_PACKAGE_VERSION "2.17.9"

#define OVS_LIB_VERSION     0
#define OVS_LIB_REVISION    0
#define OVS_LIB_AGE         0

#endif /* openvswitch/version.h */
```

Compare the `OVS_PACKAGE_STRING` define here to the same define in the
template. The template had
`"@PACKAGE_STRING@"`. The generated file has `"openvswitch 2.17.9"`. The
`2.17.9` came straight from the `AC_INIT` line in `configure.ac`. When a program
prints its version later in this lab, this is the constant it is printing.

## Experiment 6: build with make, and watch Python do real work

Compile everything with a single command. The `-j` flag with the processor
count builds in parallel and is much faster:

```bash
$ make -j$(nproc)
```

On this machine `nproc` is 4, so four compiler jobs run at once. The build
produces a very long log. Rather than abbreviate it, here is the kind of work
that scrolls past, and one category in particular that explains why Python was a
hard requirement.

Early in the build, before any C is compiled, the build runs Python to turn the
database schema into C source code. These were among the first commands the
build issued:

```
PYTHONPATH=./python":"$PYTHONPATH PYTHONDONTWRITEBYTECODE=yes /usr/bin/python3 ./ovsdb/ovsdb-idlc.in annotate ./vswitchd/vswitch.ovsschema ./lib/vswitch-idl.ann > lib/vswitch-idl.ovsidl.tmp && mv lib/vswitch-idl.ovsidl.tmp lib/vswitch-idl.ovsidl
PYTHONPATH=./python":"$PYTHONPATH PYTHONDONTWRITEBYTECODE=yes /usr/bin/python3 ./ovsdb/ovsdb-idlc.in c-idl-source lib/vswitch-idl.ovsidl > lib/vswitch-idl.c.tmp && mv lib/vswitch-idl.c.tmp lib/vswitch-idl.c
PYTHONPATH=./python":"$PYTHONPATH PYTHONDONTWRITEBYTECODE=yes /usr/bin/python3 ./ovsdb/ovsdb-idlc.in c-idl-header lib/vswitch-idl.ovsidl > lib/vswitch-idl.h.tmp && mv lib/vswitch-idl.h.tmp lib/vswitch-idl.h
```

Read what is happening. The Python program `ovsdb/ovsdb-idlc.in` is being run
by `/usr/bin/python3`. It reads the switch database schema
`vswitchd/vswitch.ovsschema` and writes out C source (`lib/vswitch-idl.c`) and a
C header (`lib/vswitch-idl.h`). Those generated C files are then compiled along
with everything else. If Python were missing, these files could not be
generated, and the build would fail before it ever reached the hand-written C.
That is why `OVS_CHECK_PYTHON3` in Experiment 4 was not optional like OpenSSL or
libcap-ng. Python is part of the build itself.

The build finished by linking the programs. These are the final link commands
for two of the daemons and one utility. Look at the libraries on each line:

```
libtool: link: gcc ... -o vswitchd/ovs-vswitchd vswitchd/bridge.o vswitchd/ovs-vswitchd.o vswitchd/system-stats.o vswitchd/xenserver.o  ofproto/.libs/libofproto.a /home/engineer/ovs_lab/ovs/lib/.libs/libsflow.a lib/.libs/libsflow.a lib/.libs/libopenvswitch.a -lssl -lcrypto -lcap-ng /home/engineer/ovs_lab/ovs/lib/.libs/libopenvswitchavx512.a -latomic -lm
libtool: link: gcc ... -o utilities/ovs-vsctl utilities/ovs-vsctl.o  lib/.libs/libopenvswitch.a -lssl -lcrypto -lcap-ng /home/engineer/ovs_lab/ovs/lib/.libs/libopenvswitchavx512.a -latomic -lm
libtool: link: gcc ... -o ovsdb/ovsdb-tool ovsdb/ovsdb-tool.o  ovsdb/.libs/libovsdb.a lib/.libs/libopenvswitch.a -lssl -lcrypto -lcap-ng /home/engineer/ovs_lab/ovs/lib/.libs/libopenvswitchavx512.a -latomic -lm
```

The `-lssl -lcrypto` on these lines is the OpenSSL library, and `-lcap-ng` is
the libcap-ng library. Seeing them here is the proof that the two optional
features detected in Experiment 4 were actually compiled and linked in, not just
detected and ignored. The build completed with no errors.

## Experiment 7: identify the binaries you just built

Before installing, look at what `make` produced. The programs are still sitting
in the build tree, not yet copied to the system. Confirm the three most
important ones are real compiled executables:

```bash
$ file vswitchd/ovs-vswitchd ovsdb/ovsdb-server utilities/ovs-vsctl
vswitchd/ovs-vswitchd: ELF 64-bit LSB pie executable, x86-64, version 1 (SYSV), dynamically linked, interpreter /lib64/ld-linux-x86-64.so.2, BuildID[sha1]=4f7ce9b3961a9e47da6d3e7a96d530934e542c08, for GNU/Linux 3.2.0, with debug_info, not stripped
ovsdb/ovsdb-server:    ELF 64-bit LSB pie executable, x86-64, version 1 (SYSV), dynamically linked, interpreter /lib64/ld-linux-x86-64.so.2, BuildID[sha1]=89101b59094f6650b85631ccee67e4adfcd00473, for GNU/Linux 3.2.0, with debug_info, not stripped
utilities/ovs-vsctl:   ELF 64-bit LSB pie executable, x86-64, version 1 (SYSV), dynamically linked, interpreter /lib64/ld-linux-x86-64.so.2, BuildID[sha1]=2379acc58ae3a3f0b0c0b09d730964bd37458ecf, for GNU/Linux 3.2.0, with debug_info, not stripped
```

All three are 64-bit ELF executables. These are the programs you compiled. Where
each one is declared in the build system is worth knowing:

- `ovs-vswitchd`, the forwarding daemon, is declared at `ovs/vswitchd/automake.mk:1`.
- `ovsdb-server`, the database daemon, is declared at `ovs/ovsdb/automake.mk:82`.
- The command-line utilities `ovs-appctl`, `ovs-ofctl`, `ovs-dpctl`, and
  `ovs-vsctl` are declared at `ovs/utilities/automake.mk:2` through line 6.

All of them link against the one core library `lib/libopenvswitch.la`, declared
at `ovs/lib/automake.mk:8`. That library is the shared heart of Open vSwitch;
the programs are thin front ends on top of it.

## Experiment 8: install into the system

Copy the programs, manual pages, scripts, and the database schema into the
system directories chosen by `configure`. This step writes under `/usr`, `/etc`,
and `/var`, so it needs root:

```bash
$ sudo make install
```

The install completed without error. Confirm where the important files landed.
First the daemons and utilities:

```bash
$ ls -la /usr/sbin/ovs-vswitchd /usr/sbin/ovsdb-server /usr/bin/ovs-vsctl /usr/bin/ovs-ofctl /usr/bin/ovs-appctl
-rwxr-xr-x 1 root root  1665416 Jun 25 12:37 /usr/bin/ovs-appctl
-rwxr-xr-x 1 root root 11976536 Jun 25 12:37 /usr/bin/ovs-ofctl
-rwxr-xr-x 1 root root 11903840 Jun 25 12:37 /usr/bin/ovs-vsctl
-rwxr-xr-x 1 root root  3527048 Jun 25 12:37 /usr/sbin/ovsdb-server
-rwxr-xr-x 1 root root 15947104 Jun 25 12:37 /usr/sbin/ovs-vswitchd
```

The two daemons went to `/usr/sbin` and the operator utilities went to
`/usr/bin`, which is the conventional split between system daemons and
user-facing commands. Next the startup helper script and the database schema:

```bash
$ ls -la /usr/share/openvswitch/scripts/ovs-ctl
-rwxr-xr-x 1 root root 18944 Jun 25 12:37 /usr/share/openvswitch/scripts/ovs-ctl
$ ls -la /usr/share/openvswitch/vswitch.ovsschema
-rw-r--r-- 1 root root 26720 Jun 25 12:37 /usr/share/openvswitch/vswitch.ovsschema
```

`ovs-ctl` is the script that starts the daemons in the correct order, used in
Experiment 10. The schema file is the blueprint for the configuration database
that `ovsdb-server` will create.

## Experiment 9: verify the installed versions

The programs are now on the system path. Confirm that and check their versions.
This is the moment the version constant from Experiment 5 surfaces to the user.

```bash
$ which ovs-vsctl ovs-vswitchd ovsdb-server
/usr/bin/ovs-vsctl
/usr/sbin/ovs-vswitchd
/usr/sbin/ovsdb-server
```

```bash
$ ovs-vsctl --version
ovs-vsctl (Open vSwitch) 2.17.9
DB Schema 8.3.0
$ ovs-vswitchd --version
ovs-vswitchd (Open vSwitch) 2.17.9
```

Both report `2.17.9`. Trace that number backward: it came from the
`OVS_PACKAGE_VERSION` constant in the generated
`include/openvswitch/version.h`, which came from the
`@PACKAGE_VERSION@` placeholder in the template, which `configure` filled from
the `AC_INIT(openvswitch, 2.17.9, ...)` line in `configure.ac`. The chain from
source to running program is complete. Recall that at the very start of this
lab, `ovs-vsctl show` printed `command not found`. Now `ovs-vsctl` exists and
reports its version. The userspace is installed.

## Experiment 10: start the daemons in the correct order

Open vSwitch userspace is two daemons, and the order they start in matters.
`ovsdb-server` must come first because it holds the configuration database.
`ovs-vswitchd` comes second and immediately connects to `ovsdb-server` over a
local Unix socket to read its configuration. Starting them in the wrong order, or
starting `ovs-vswitchd` with no database to talk to, does not work.

You could start each daemon by hand, but Open vSwitch ships a script that does
the whole sequence correctly. It is `ovs-ctl`, and its logic lives in
`utilities/ovs-ctl.in`. The database startup is the `do_start_ovsdb()` function
in that file, and the forwarding daemon startup is `do_start_forwarding()`. Run
it:

```bash
$ sudo /usr/share/openvswitch/scripts/ovs-ctl start
 * /etc/openvswitch/conf.db does not exist
 * Creating empty database /etc/openvswitch/conf.db
 * Starting ovsdb-server
 * system ID not configured, please use --system-id
 * Configuring Open vSwitch system IDs
 * Inserting openvswitch module
 * Starting ovs-vswitchd
 * Enabling remote OVSDB managers
```

Read this output line by line, because it is the entire startup sequence laid
out in front of you:

1. The database file `/etc/openvswitch/conf.db` did not exist, so `ovs-ctl`
   created an empty one from the schema. This is the database under `/etc`
   because we set `--sysconfdir=/etc`.
2. `Starting ovsdb-server`. The database daemon comes up first.
3. A note that no system ID is configured. This is informational and harmless
   for a single lab machine. It matters only when a switch is managed by an
   external controller fleet.
4. `Inserting openvswitch module`. This is the moment the kernel datapath module
   gets loaded. Recall from the baseline that `lsmod` showed it was not loaded.
   `ovs-ctl` loaded it now because `ovs-vswitchd` needs it.
5. `Starting ovs-vswitchd`. The forwarding daemon comes up second, after the
   database it depends on.

Confirm the two daemons are actually running as processes:

```bash
$ ps -C ovsdb-server,ovs-vswitchd -o pid,comm
    PID COMMAND
 910290 ovsdb-server
 910310 ovs-vswitchd
```

Both are running. Confirm that the kernel module is now loaded, which it was not
at baseline:

```bash
$ lsmod | grep openvswitch
openvswitch           176128  0
nsh                    16384  1 openvswitch
nf_conncount           24576  1 openvswitch
nf_nat                 49152  1 openvswitch
nf_conntrack          172032  3 nf_nat,openvswitch,nf_conncount
nf_defrag_ipv6         24576  2 nf_conntrack,openvswitch
libcrc32c              16384  5 nf_conntrack,nf_nat,openvswitch,btrfs,raid456
```

The `openvswitch` module is loaded, and below it are the kernel modules it
depends on: connection tracking (`nf_conntrack`), network address translation
(`nf_nat`), connection counting (`nf_conncount`), the Network Service Header
module (`nsh`), and others. Open vSwitch leans on these existing kernel
subsystems rather than reimplementing them.

Now try to read the configuration as your normal user:

```bash
$ ovs-vsctl show
ovs-vsctl: unix:/var/run/openvswitch/db.sock: database connection failed (Permission denied)
```

This is an instructive failure, not a mistake. The command failed with
`Permission denied` on the database socket. Look at who owns that socket:

```bash
$ ls -l /var/run/openvswitch/db.sock
srwxr-x--- 1 root root 0 Jun 25 12:38 /var/run/openvswitch/db.sock
```

The leading `s` means it is a socket. The permissions `srwxr-x---` and the
owner `root root` mean only root, and members of the root group, may connect.
Your normal user is neither, so the connection is refused. The fix is simply to
run the command as root. Do that, and read the empty starting configuration:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
```

The long hexadecimal string is the unique identifier of this Open vSwitch
instance, generated when the database was created. The only other line is
`ovs_version: "2.17.9"`. There are no bridges yet. The switch is running but
empty, like a brand-new chassis with no VLANs or interfaces configured.

## Experiment 11: create your first bridge and watch the kernel react

A bridge in Open vSwitch is the equivalent of a switch instance: a forwarding
domain that ports attach to. Create one named `br0`:

```bash
$ sudo ovs-vsctl add-br br0
```

The command printed nothing, which means success. Look at the configuration
now:

```bash
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    Bridge br0
        Port br0
            Interface br0
                type: internal
    ovs_version: "2.17.9"
```

There is now a bridge `br0`. Notice that creating a bridge automatically created
a port also named `br0` with an interface of `type: internal`. That internal
interface is the bridge's own local port, the equivalent of a switch virtual
interface: it is how the host itself can send and receive on the bridge. This is
pure userspace configuration so far, held in the database. The interesting
question is whether it reached the kernel.

It did. Ask the kernel directly what Open vSwitch devices exist now. Recall that
at baseline this command printed nothing:

```bash
$ ip link show type openvswitch
4: ovs-system: <BROADCAST,MULTICAST> mtu 1500 qdisc noop state DOWN mode DEFAULT group default qlen 1000
    link/ether a6:0b:d0:01:23:b3 brd ff:ff:ff:ff:ff:ff
5: br0: <BROADCAST,MULTICAST> mtu 1500 qdisc noop state DOWN mode DEFAULT group default qlen 1000
    link/ether 86:7d:2b:af:6f:49 brd ff:ff:ff:ff:ff:ff
```

Two devices appeared in the kernel. Device 5 is `br0`, the bridge you just
created. Device 4 is `ovs-system`, which is the single kernel datapath device
that Open vSwitch uses internally for all of its bridges. You did not ask for
`ovs-system`; it was created the first time a datapath was needed.

Confirm the same thing from Open vSwitch's own view of the kernel datapath:

```bash
$ sudo ovs-dpctl show
system@ovs-system:
  lookups: hit:0 missed:0 lost:0
  flows: 0
  masks: hit:0 total:0 hit/pkt:0.00
  caches:
    masks-cache: size:256
  port 0: ovs-system (internal)
  port 1: br0 (internal)
```

The datapath is named `system@ovs-system`. It currently holds zero flows
(nothing has been forwarded yet), and it has two ports: port 0 is the internal
`ovs-system` device, and port 1 is `br0`. This is the proof that the userspace
you built from source is genuinely programming the kernel datapath. The
configuration you typed into `ovs-vsctl` traveled from the database, through
`ovs-vswitchd`, and into the kernel module, which created a real datapath and a
real port. The control plane and the data plane are talking.

## Experiment 12: tear down to a clean state

Always return the machine to the state you found it in. Per the single-topic
rule for this curriculum, you finish, verify, and tear down one experiment
before starting the next. Delete the bridge first:

```bash
$ sudo ovs-vsctl del-br br0
$ sudo ovs-vsctl show
9558b75c-0608-4591-8e7e-b154a0188329
    ovs_version: "2.17.9"
```

The bridge is gone; the configuration is back to just the instance ID and the
version. Now stop the daemons:

```bash
$ sudo /usr/share/openvswitch/scripts/ovs-ctl stop
 * Exiting ovs-vswitchd (910310)
 * Exiting ovsdb-server (910290)
```

The output reports each daemon exiting by PID, and it stops them in the reverse
of the start order: the forwarding daemon `ovs-vswitchd` first, then the
database daemon `ovsdb-server`. Note that the PIDs match the ones `ps` showed in
Experiment 10. Confirm both daemons are truly gone:

```bash
$ ps -C ovsdb-server,ovs-vswitchd -o pid,comm
    PID COMMAND
```

Only the header line is printed, with no process rows, so neither daemon is
running. Confirm there are no Open vSwitch devices left in the kernel:

```bash
$ ip link show type openvswitch
```

This printed nothing, matching the baseline. One subtlety to understand: `ovs-ctl
stop` stops the daemons but it does not unload the `openvswitch` kernel module.
If you run `lsmod | grep openvswitch` now, the module is still loaded. That is
normal and harmless; a loaded-but-idle module does nothing on its own, and Lab
02 examines that module in detail. The userspace, which is what this lab built,
is fully stopped and the machine is back to a clean control-plane state.

## What you proved in this lab

You started on a machine with no compiler and no Open vSwitch, and you finished
with Open vSwitch 2.17.9 built from source, installed, run, and verified to
control the kernel datapath. Along the way you saw the concrete reasons behind
each build requirement: the autotools because this is a Git tree, Python because
the build generates C code from the database schema, OpenSSL and libcap-ng as
optional features that you watched get detected and then linked in. You saw the
version number travel from one line of `configure.ac` all the way to the
`--version` output. You saw the two daemons start in the order their dependency
demands, and you watched a single `add-br` command create a real device in the
Linux kernel.

The one piece you did not build is the kernel module itself. When `ovs-ctl`
said `Inserting openvswitch module`, it loaded a module that was already present
on this machine, shipped with the Ubuntu kernel. Whether you can or should build
that module yourself, and what happens when you try on this specific kernel, is
the subject of Lab 02.
