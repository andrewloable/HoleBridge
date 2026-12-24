#import "SystemResolver.h"

#include <resolv.h>

NSData *SystemResolve(NSData *query) {
  struct __res_state state = {0};
  if (res_ninit(&state) != 0) return nil;
  state.retrans = 2;
  state.retry = 1;
  u_char answer[4096];
  int length = res_nsend(&state, query.bytes, (int)query.length, answer, sizeof(answer));
  res_ndestroy(&state);
  if (length < 12) return nil;
  return [NSData dataWithBytes:answer length:MIN((size_t)length, sizeof(answer))];
}
