// Homebrew on Apple Silicon is not on clang's default search path and libaec ships no pkg-config file.
#if __has_include(<libaec.h>)
#include <libaec.h>
#else
#include "/opt/homebrew/include/libaec.h"
#endif
