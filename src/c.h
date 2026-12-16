/* C headers for @import("c"), translated by build.zig. The toolkit
 * uses the same module; wstk-client.h has the headers it needs. */
#include "wstk-client.h"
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
#include "ext-session-lock-v1-client-protocol.h"
#include "xdg-output-unstable-v1-client-protocol.h"
#include "alpha-modifier-v1-client-protocol.h"
