/* C headers for @import("c"), translated by build.zig. The toolkit
 * uses the same module; wstk-lock.h has the headers it and the lock
 * display need. */
#include "wstk-lock.h"
#include <grp.h>
#include <shadow.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/signalfd.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/eventfd.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <linux/vt.h>
#include <linux/kd.h>
#include <drm/drm.h>
#include <pthread.h>
#include <security/pam_appl.h>
#include "shim.h"
