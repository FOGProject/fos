#
# Makefile for the fog initrd binaries
#
#
all: fogmbrfix fogzchunk
fogmbrfix:
	$(CXX) $(CXXFLAGS) -o fogmbrfix fogmbrfix.cpp
fogzchunk:
	$(CC) -std=c99 $(CFLAGS) -o fogzchunk fogzchunk.c $(LDFLAGS) -lzstd -lpthread
clean:
	rm -f *.o fogmbrfix fogzchunk
