CFLAGS ?= -O2 -Wall -Wextra -Wno-unused-parameter -Wno-unused-result
all: chain_stage chain_run
chain_stage: chain_stage.c chain.h stb_image.h
	$(CC) $(CFLAGS) -o $@ chain_stage.c -lm

# 실제 영상 전처리 단계 (OpenCV). sudo apt install libopencv-dev pkg-config 후: make CV=1
ifdef CV
all: chain_stage_cv
endif
chain_stage_cv: chain_stage.c cv_work.cpp chain.h stb_image.h
	$(CC) $(CFLAGS) -DCHAIN_CV -c -o chain_stage_cv.o chain_stage.c
	$(CXX) -O2 -std=c++11 $$(pkg-config --cflags opencv4) -c -o cv_work.o cv_work.cpp
	$(CXX) -o $@ chain_stage_cv.o cv_work.o -lm $$(pkg-config --libs opencv4)
chain_run: chain_run.c chain.h stb_image.h
	$(CC) $(CFLAGS) -o $@ chain_run.c -lm
clean:
	rm -f chain_stage chain_run chain_stage_cv *.o
.PHONY: all clean
