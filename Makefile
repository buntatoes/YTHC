HLC ?= hlc
OPT ?= -O2
SHIM_OBJS = build/mpris_shim.o build/desktop_shim.o build/audio_tap_shim.o build/image_shim.o
SHIM_LIBS = -lgio-2.0 -lgobject-2.0 -lglib-2.0 -lpulse-simple -lpulse -lturbojpeg -lpng16 -lwebp -lm

.PHONY: all shims build test install clean

all: build

shims:
	./bin/build-shim

build: shims
	$(HLC) build $(OPT) -I src $(SHIM_OBJS) $(SHIM_LIBS) -o build/ythc

test: shims
	$(HLC) test -I src $(SHIM_OBJS) $(SHIM_LIBS) tests/ythc_test.hln

install:
	./bin/install-user

clean:
	rm -rf build
