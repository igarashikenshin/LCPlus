.PHONY: all clean

all:
	@./build.sh

clean:
	@rm -f LCPlus.dylib LCPlus_*.deb LCPlus.zip LCPlus.plist
