# NimScript compiler configuration for moejs.
# The memory manager is chosen per build/test task (see nimojs.nimble);
# the library supports refc, orc and yrc.
switch("threads", "on")
switch("path", "src")
