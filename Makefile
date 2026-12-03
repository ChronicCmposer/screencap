APP        := build/screencap.app
BIN        := $(APP)/Contents/MacOS/screencap
OBJ        := build/screencap
# Stable designated requirement: ad-hoc signatures are otherwise identified by their code
# hash, so every rebuild would look like a new app to TCC (camera/microphone prompts again).
REQ        := designated => identifier "local.screencap"
SRCS       := $(wildcard src/*.m)
HDRS       := $(wildcard src/*.h)
CFLAGS     := -fobjc-arc -fmodules -Wall -Wextra -O2 -g -mmacosx-version-min=14.0
FRAMEWORKS := -framework Cocoa -framework AVFoundation -framework CoreMedia -framework CoreMediaIO \
              -framework CoreAudio -framework IOKit -framework QuartzCore

.PHONY: all run selftest clean

all: $(APP)

# Link outside the bundle so the -g dSYM lands in build/, not inside the signed app.
$(OBJ): $(SRCS) $(HDRS)
	@mkdir -p build
	clang $(CFLAGS) $(FRAMEWORKS) -o $@ $(SRCS)

$(BIN): $(OBJ)
	@mkdir -p $(dir $@)
	cp $(OBJ) $@

$(APP): $(BIN) Info.plist
	cp Info.plist $(APP)/Contents/Info.plist
	codesign --force --sign - --requirements '=$(REQ)' $(APP)
	@touch $(APP)

run: all
	open $(APP)

selftest: all
	$(BIN) --selftest

clean:
	rm -rf build
