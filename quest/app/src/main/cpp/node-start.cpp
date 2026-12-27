// Starts Node.js inside the app with the Cinestash background service (the same service the LG TV
// app runs). Node's console output goes to logcat under "CinestashNode".
#include <jni.h>
#include <android/log.h>
#include <pthread.h>
#include <unistd.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include "node.h"

namespace {

struct Pipe { int fds[2]; int priority; };
Pipe outPipe{{-1, -1}, ANDROID_LOG_INFO};
Pipe errPipe{{-1, -1}, ANDROID_LOG_ERROR};

void *pump(void *arg) {
  Pipe *p = static_cast<Pipe *>(arg);
  char buf[2048];
  ssize_t n;
  while ((n = read(p->fds[0], buf, sizeof buf - 1)) > 0) {
    if (buf[n - 1] == '\n') --n;
    buf[n] = 0;
    __android_log_write(p->priority, "CinestashNode", buf);
  }
  return nullptr;
}

void redirect(Pipe &p, int fd) {
  if (pipe(p.fds) != 0) return;
  dup2(p.fds[1], fd);
  pthread_t t;
  if (pthread_create(&t, nullptr, pump, &p) == 0) pthread_detach(t);
}

}  // namespace

extern "C" JNIEXPORT jint JNICALL
Java_com_cinestash_quest_NodeRunner_startNode(JNIEnv *env, jclass, jobjectArray args) {
  setvbuf(stdout, nullptr, _IOLBF, 0);
  setvbuf(stderr, nullptr, _IONBF, 0);
  redirect(outPipe, STDOUT_FILENO);
  redirect(errPipe, STDERR_FILENO);

  // Node (libuv) expects the arguments in one block of memory, one after another.
  jsize argc = env->GetArrayLength(args);
  std::vector<std::string> values;
  size_t total = 0;
  for (jsize i = 0; i < argc; i++) {
    auto s = static_cast<jstring>(env->GetObjectArrayElement(args, i));
    const char *chars = env->GetStringUTFChars(s, nullptr);
    values.emplace_back(chars);
    env->ReleaseStringUTFChars(s, chars);
    env->DeleteLocalRef(s);
    total += values.back().size() + 1;
  }
  char *block = static_cast<char *>(calloc(total, 1));
  char **argv = static_cast<char **>(calloc(argc + 1, sizeof(char *)));
  char *at = block;
  for (jsize i = 0; i < argc; i++) {
    memcpy(at, values[i].c_str(), values[i].size());
    argv[i] = at;
    at += values[i].size() + 1;
  }
  return node::Start(argc, argv);   // runs until the service stops (normally never)
}
