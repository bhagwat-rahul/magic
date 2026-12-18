# Installing Magic on macOS (Tested on Big Sur)
## With Brew
Get [Homebrew](https://brew.sh).

```sh
brew install cairo tcl-tk@8 python3 gnu-sed
brew install --cask xquartz
./scripts/configure_mac
# If you have both TCL8 and TCL9 installed you may need to verify which was selected.
make prepare
make -j$(sysctl -n hw.ncpu)
make install # may need sudo depending on your setup
```

> Optional: `coreutils` (for GNU `gdate`) is **not required** — reproducible
> `SOURCE_DATE_EPOCH` builds work with the native BSD `date` too, and `configure`
> auto-detects either. Install it (`brew install coreutils`) only if you prefer
> GNU `date`.

## Without Brew
Get [XQuartz](https://github.com/XQuartz/XQuartz)

### Build Tcl for X11

We are following the instructions from xschem (https://github.com/StefanSchippers/xschem/blob/master/README_MacOS.md). 

* Download Tcl from https://prdownloads.sourceforge.net/tcl/tcl8.6.10-src.tar.gz

We are using not `opt` but `opt2` so that this Tcl does not interfere with `tcl-tk` from HomeBrew.

Extract the Tcl sources and then go to the unix folder and execute the following commands::
```
./configure --prefix=/usr/local/opt2/tcl-tk  
make
make install
```

### Build Tk for X11

* Download Tk from https://prdownloads.sourceforge.net/tcl/tk8.6.10-src.tar.gz

Extract Tk source and then go to the unix folder:

NOTE: before running 'make' inspect the Makefile and ensure the LIB_RUNTIME_DIR is set as follows. Make the correction if not:
```
LIB_RUNTIME_DIR         = $(libdir)
```

```
./configure --prefix=/usr/local/opt2/tcl-tk \
--with-tcl=/usr/local/opt2/tcl-tk/lib --with-x \
--x-includes=/opt/X11/include --x-libraries=/opt/X11/lib  
make
make install
```

### Build magic

We need to provide this `tcl-tk` and suppress compilation errors.

```
./configure --with-tcl=/usr/local/opt2/tcl-tk/lib \
--with-tk=/usr/local/opt2/tcl-tk/lib \
--x-includes=/opt/X11/include \
--x-libraries=/opt/X11/lib \
CFLAGS=-Wno-error=implicit-function-declaration
make
make install
```

## If facing issue with layout window not opening / XQuartz:
Make sure that the output of the following command is ```:0```.
```
echo $DISPLAY
```
if the above command doesn't display ```:0``` then add the following line in ```.zshrc```.
```
export PATH="/opt/X11/bin:$PATH"
```
Close & reopen terminal to load the path. Then set display manually to ```0``` by using the following command.
```
export DISPLAY=:0
```
Now  ```echo DISPLAY``` should give ```:0``` as output.

## Experimental Tk Aqua GUI without XQuartz

This build requires a Metal-capable Mac and native macOS Tk. Metal draws the
layout, highlights and vector labels using cached font outlines. Tk and Core
Graphics still draw ordinary text, palette swatches and vector labels with
complex clipping. Magic compiles the shaders at startup. Use a clean tree
and matching Tcl and Tk installations.

All tools currently share a crosshair. Like the default XQuartz keymap,
Aqua reports numeric keypad digits but not the Num Lock-off navigation
keys (such as `XK_KP_Left`). The regular arrow keys work as usual.

Prefer Tcl/Tk 9.1 for Aqua. Tk 9 renders widgets into a persistent bitmap
before updating the macOS window layer. This can make frequent GUI updates,
such as the cursor coordinate readout, much faster. Tcl/Tk 8.6 also works:
use `tcl-tk@8` instead of `tcl-tk` in both Homebrew commands below. Rebuild
Magic when switching major versions.

```sh
brew install tcl-tk python3 gnu-sed make
tcl=$(brew --prefix tcl-tk)
CFLAGS="-O2 -isysroot $(xcrun --show-sdk-path)" ./configure --with-aqua \
    --with-tcl="$tcl" --with-tk="$tcl" --with-tclincls="$tcl/include/tcl-tk" \
    --with-tkincls="$tcl/include/tcl-tk" --prefix="$HOME/.local/magic-aqua"
gmake -j$(sysctl -n hw.ncpu) DOCS_TARGET=
gmake install
echo 'source graphics/testAqua.tcl' | "$HOME/.local/magic-aqua/bin/magic" -noconsole -T scmos -rcfile /dev/null
"$HOME/.local/magic-aqua/bin/magic" -noconsole
```
