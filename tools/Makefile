CC ?= cc
CFLAGS ?= -Os -flto -ffunction-sections -fdata-sections -Wall -Wextra -Wpedantic
override CFLAGS += -std=c11 -pthread
LDFLAGS ?= -flto -Wl,--gc-sections
LDLIBS := -lpthread -lm

ifeq ($(NO_X11),1)
override CFLAGS += -DAGENT_BOARD_NO_X11
else
X11_CFLAGS := $(shell pkg-config --cflags x11 2>/dev/null)
X11_LIBS   := $(shell pkg-config --libs x11 2>/dev/null)
ifeq ($(strip $(X11_LIBS)),)
X11_LIBS := -lX11
endif
override CFLAGS += $(X11_CFLAGS)
LDLIBS += $(X11_LIBS)

# Auto-detect libXext for MIT-SHM (override with USE_XSHM=0 to disable)
XEXT_OK := $(shell pkg-config --exists xext 2>/dev/null && echo 1 || echo 0)
USE_XSHM ?= $(XEXT_OK)
ifeq ($(USE_XSHM),1)
override CFLAGS += -DAGENT_BOARD_USE_XSHM $(shell pkg-config --cflags xext 2>/dev/null)
LDLIBS += $(or $(shell pkg-config --libs xext 2>/dev/null),-lXext)
endif

# The window's icon: icons/wimsy-aogo.svg drawn at 64x64 into agent-board-icon.h by rsvg-convert, magick and xxd
ICON_TOOLS := $(shell for t in rsvg-convert magick xxd; do command -v $$t >/dev/null 2>&1 || echo $$t; done)
ifeq ($(strip $(ICON_TOOLS)),)
override CFLAGS += -DAGENT_BOARD_ICON
ICON_H := agent-board-icon.h
else
$(warning agent-board: $(ICON_TOOLS) not on PATH, so the window gets no icon)
ICON_H :=
endif
endif

.PHONY: all test strip clean
all: agent-board

agent-board: agent-board.c $(ICON_H)
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS) $(LDLIBS)

agent-board-icon.h: icons/wimsy-aogo.svg
	rsvg-convert -w 64 -h 64 $< | magick png:- -depth 8 rgba:- > $@.rgba
	test "$$(wc -c < $@.rgba)" = 16384 || { echo "agent-board: $@.rgba is $$(wc -c < $@.rgba) bytes, not 64x64x4 = 16384"; exit 1; }
	xxd -i -n agent_board_icon_rgba $@.rgba > $@.tmp && mv $@.tmp $@ && rm -f $@.rgba

strip: agent-board
	strip --strip-unneeded agent-board

test: agent-board
	./test-agent-board.sh

clean:
	rm -f agent-board agent-board-icon.h
