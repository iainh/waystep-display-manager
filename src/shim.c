/* What Zig cannot translate: signal dispositions (SIG_DFL and SIG_IGN are
 * casts of integers to function pointers). */
#include <signal.h>
#include "shim.h"

void wdm_signal_default(int sig)
{
	signal(sig, SIG_DFL);
}

void wdm_signal_ignore(int sig)
{
	signal(sig, SIG_IGN);
}
