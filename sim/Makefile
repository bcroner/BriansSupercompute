CXX ?= clang++
CXXFLAGS := -std=c++20 -O3 -Wall -Wextra -Iinclude

TARGET := build/bsc_sim
SRCS := src/supercompute_fabric.cpp src/main.cpp

all: $(TARGET)

$(TARGET): $(SRCS)
	@mkdir -p build
	$(CXX) $(CXXFLAGS) $(SRCS) -o $(TARGET)

bench: $(TARGET)
	./$(TARGET) 1 17 4194304
	@echo ""
	./$(TARGET) 4 4 4194304

clean:
	rm -rf build
