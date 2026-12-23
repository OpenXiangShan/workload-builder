#pragma once

#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <sys/wait.h>
#include <unistd.h>

namespace fleetbench_roi {

inline bool Enabled() {
  const char* value = std::getenv("FLEETBENCH_PROFILING");
  return value != nullptr && std::strcmp(value, "1") == 0;
}

// Emit the SimPoint begin marker (debug call code 257 == 0x101) through the
// guest's /bin/nemu-trap helper and wait for it to exit cleanly.
inline bool Start() {
  constexpr const char* kHelper = "nemu-trap";
  const pid_t child = fork();
  if (child == 0) {
    execl("/bin/nemu-trap", kHelper, "257", static_cast<char*>(nullptr));
    execlp(kHelper, kHelper, "257", static_cast<char*>(nullptr));
    _exit(127);
  }
  if (child < 0) return false;
  int status = 0;
  pid_t waited = 0;
  do {
    waited = waitpid(child, &status, 0);
  } while (waited < 0 && errno == EINTR);
  return waited == child && WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

}  // namespace fleetbench_roi
