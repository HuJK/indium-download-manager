// Asks the system's resolver for any record of a name (DMLinux's name server). Apple's systems have dnssd for it.
#ifndef INDIUM_LOOKUP_H
#define INDIUM_LOOKUP_H

// Waits at most `milliseconds`. How long the whole answer is, a DNS message; -1: there is none.
int indium_lookup(const char *name, int dns_class, int type, unsigned char *answer, int size, int milliseconds);

#endif
