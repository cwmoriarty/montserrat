CC ?= cc
AR ?= ar
PREFIX ?= /usr/local
DESTDIR ?=
BUILD ?= build
COWFS_DIR ?= ../../Sources/CCowFS
AEX_INC ?= ../out/include
AEX_LIB ?= ../out/lib/libappleexplorer.a
FUSE_PREFIX ?= /usr/local

CPPFLAGS += -I$(COWFS_DIR)/include -I$(COWFS_DIR) -I$(AEX_INC)
CFLAGS ?= -O2 -Wall -Wextra -std=c11
LDLIBS += -lpthread
FUSE_CFLAGS ?= -I$(FUSE_PREFIX)/include/fuse3
FUSE_LIBS ?= -L$(FUSE_PREFIX)/lib -lfuse3 -Wl,-rpath,$(FUSE_PREFIX)/lib

LIB_OBJS := \
	$(BUILD)/cowfs_core.o \
	$(BUILD)/cowfs_luks_lvm.o \
	$(BUILD)/cowfs_argon2.o \
	$(BUILD)/cowfs_raid_lvm.o

STATIC_LIB := $(BUILD)/libcowfs.a
BINS := $(BUILD)/montserrat-mapper

.PHONY: all clean install

all: $(STATIC_LIB) $(BINS)

$(BUILD):
	mkdir -p $(BUILD)

$(BUILD)/%.o: $(COWFS_DIR)/%.c $(COWFS_DIR)/include/cowfs_bridge.h $(COWFS_DIR)/cowfs_internal.h | $(BUILD)
	$(CC) $(CPPFLAGS) $(CFLAGS) -c $< -o $@

$(STATIC_LIB): $(LIB_OBJS)
	rm -f $@
	$(AR) rcs $@ $(LIB_OBJS)

$(BUILD)/montserrat-mapper: montserrat_mapper.c $(STATIC_LIB)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(FUSE_CFLAGS) $< $(STATIC_LIB) $(AEX_LIB) $(LDLIBS) $(FUSE_LIBS) -o $@

install: all
	mkdir -p "$(DESTDIR)$(PREFIX)/include" "$(DESTDIR)$(PREFIX)/lib" "$(DESTDIR)$(PREFIX)/bin"
	cp -p $(COWFS_DIR)/include/cowfs_bridge.h "$(DESTDIR)$(PREFIX)/include/cowfs_bridge.h"
	cp -p $(STATIC_LIB) "$(DESTDIR)$(PREFIX)/lib/libcowfs.a"
	cp -p $(BUILD)/montserrat-mapper "$(DESTDIR)$(PREFIX)/bin/montserrat-mapper"

clean:
	rm -rf $(BUILD)
