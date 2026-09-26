CC ?= cc
TARGET_MACHINE := $(shell $(CC) -dumpmachine 2>/dev/null)
ifneq ($(strip $(TARGET_MACHINE)),)
BUILD_LINUX := $(if $(findstring linux,$(TARGET_MACHINE)),Linux,)
else
UNAME_S := $(shell uname -s)
BUILD_LINUX := $(or $(if $(CROSSCOMPILE),Linux,),$(if $(findstring linux,$(CC)),Linux,),$(filter Linux,$(UNAME_S)))
endif

PRIV_DIR := $(if $(MIX_APP_PATH),$(MIX_APP_PATH)/priv,priv)
NIF_TARGET := $(PRIV_DIR)/sunxi_cedar_nif.so
WORKER_TARGET := $(PRIV_DIR)/sunxi_cedar_worker

NIF_SRC := c_src/sunxi_cedar_nif.c
NIF_HDR := c_src/sunxi_g2d_uapi.h
WORKER_SRC := c_src/sunxi_cedar_worker.c
WORKER_HDR := c_src/cedar_abi.h

ERTS_INCLUDE_DIR ?= $(shell erl -noshell -eval 'io:format("~s/erts-~s/include", [code:root_dir(), erlang:system_info(version)]), halt().')

CFLAGS_BASE := -std=c11 -O2 -Wall -Wextra -Werror
SAN_FLAGS :=

ifeq ($(ASAN),1)
SAN_FLAGS := -fsanitize=address,undefined -fno-omit-frame-pointer -g
endif

ifeq ($(BUILD_LINUX),Linux)
NIF_CFLAGS := $(CFLAGS_BASE) -fPIC -D_GNU_SOURCE -D_FILE_OFFSET_BITS=64 -I$(ERTS_INCLUDE_DIR)
NIF_LDFLAGS := -shared -Wl,--as-needed -lpthread
WORKER_CFLAGS := $(CFLAGS_BASE) -D_GNU_SOURCE -D_FILE_OFFSET_BITS=64 $(SAN_FLAGS)
WORKER_LDFLAGS := -Wl,--as-needed -ldl $(SAN_FLAGS)
else
NIF_CFLAGS := $(CFLAGS_BASE) -fPIC -I$(ERTS_INCLUDE_DIR)
NIF_LDFLAGS := -dynamiclib -undefined dynamic_lookup
WORKER_CFLAGS := $(CFLAGS_BASE) $(SAN_FLAGS)
WORKER_LDFLAGS := $(SAN_FLAGS)
endif

.PHONY: all clean

all: $(NIF_TARGET) $(WORKER_TARGET)

$(NIF_TARGET): $(NIF_SRC) $(NIF_HDR)
	@mkdir -p $(PRIV_DIR)
	$(CC) $(NIF_CFLAGS) $(CFLAGS) -o $@ $(NIF_SRC) $(NIF_LDFLAGS) $(LDFLAGS)

$(WORKER_TARGET): $(WORKER_SRC) $(WORKER_HDR)
	@mkdir -p $(PRIV_DIR)
	$(CC) $(WORKER_CFLAGS) $(CFLAGS) -o $@ $(WORKER_SRC) $(WORKER_LDFLAGS) $(LDFLAGS)

clean:
	rm -rf $(NIF_TARGET) $(WORKER_TARGET) priv/sunxi_cedar_nif.so priv/sunxi_cedar_worker $(PRIV_DIR)/*.dSYM priv/*.dSYM
