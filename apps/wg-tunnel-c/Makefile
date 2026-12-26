CC ?= cc
CFLAGS ?= -std=c11 -D_GNU_SOURCE -D_DEFAULT_SOURCE -O2 -Wall -Wextra -Werror
LDFLAGS ?= -lpthread

TARGET = wg-tunnel
TEST_TARGET = test-wg-tunnel
LIB_SRCS = wireguard.c wg_tunnel.c

.PHONY: all test clean

all: $(TARGET)

$(TARGET): main.c $(LIB_SRCS) wireguard.h wg_tunnel.h
	$(CC) $(CFLAGS) -o $(TARGET) main.c $(LIB_SRCS) $(LDFLAGS)

$(TEST_TARGET): test_main.c $(LIB_SRCS) wireguard.h wg_tunnel.h
	$(CC) $(CFLAGS) -o $(TEST_TARGET) test_main.c $(LIB_SRCS) $(LDFLAGS)

test: $(TEST_TARGET)
	./$(TEST_TARGET)

clean:
	rm -f $(TARGET) $(TEST_TARGET)
