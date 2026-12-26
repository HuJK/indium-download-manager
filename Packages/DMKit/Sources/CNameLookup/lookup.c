#include "CNameLookup.h"

#if defined(_WIN32)
#include <winsock2.h>
#include <windows.h>
#include <windns.h>
#include <stdlib.h>
#include <string.h>

#pragma comment(lib, "dnsapi.lib")

// A record's data has at most 64 KB.
struct out {
    uint8_t bytes[65535];
    size_t size;
    int is_bad;
};

static void put(struct out *out, const void *bytes, size_t size) {
    if (size > sizeof(out->bytes) - out->size) {
        out->is_bad = 1;
        return;
    }
    memcpy(out->bytes + out->size, bytes, size);
    out->size += size;
}

static void put16(struct out *out, uint16_t value) {
    uint8_t bytes[2] = {(uint8_t) (value >> 8), (uint8_t) value};
    put(out, bytes, 2);
}

static void put32(struct out *out, uint32_t value) {
    put16(out, (uint16_t) (value >> 16));
    put16(out, (uint16_t) value);
}

static void put_name(struct out *out, const char *name) {
    while (name != NULL && *name != 0) {
        const char *end = strchr(name, '.');
        size_t size = end != NULL ? (size_t) (end - name) : strlen(name);
        if (size > 63) {
            out->is_bad = 1;
            return;
        }
        if (size > 0) {
            uint8_t length = (uint8_t) size;
            put(out, &length, 1);
            put(out, name, size);
        }
        if (end == NULL)
            break;
        name = end + 1;
    }
    uint8_t end = 0;
    put(out, &end, 1);
}

/// 0: a type not known here.
static int write_data(struct out *out, const DNS_RECORDA *record) {
    out->size = 0;
    out->is_bad = 0;
    switch (record->wType) {
    case DNS_TYPE_A: put(out, &record->Data.A.IpAddress, 4); break;
    case DNS_TYPE_AAAA: put(out, &record->Data.AAAA.Ip6Address, 16); break;
    case DNS_TYPE_NS:
    case DNS_TYPE_CNAME:
    case DNS_TYPE_PTR:
    case DNS_TYPE_DNAME: put_name(out, record->Data.PTR.pNameHost); break;
    case DNS_TYPE_MX:
        put16(out, record->Data.MX.wPreference);
        put_name(out, record->Data.MX.pNameExchange);
        break;
    case DNS_TYPE_SRV:
        put16(out, record->Data.SRV.wPriority);
        put16(out, record->Data.SRV.wWeight);
        put16(out, record->Data.SRV.wPort);
        put_name(out, record->Data.SRV.pNameTarget);
        break;
    case DNS_TYPE_SOA:
        put_name(out, record->Data.SOA.pNamePrimaryServer);
        put_name(out, record->Data.SOA.pNameAdministrator);
        put32(out, record->Data.SOA.dwSerialNo);
        put32(out, record->Data.SOA.dwRefresh);
        put32(out, record->Data.SOA.dwRetry);
        put32(out, record->Data.SOA.dwExpire);
        put32(out, record->Data.SOA.dwDefaultTtl);
        break;
    case DNS_TYPE_TEXT:
        for (DWORD i = 0; i < record->Data.TXT.dwStringCount; i++) {
            size_t size = strlen(record->Data.TXT.pStringArray[i]);
            uint8_t length = (uint8_t) size;
            if (size > 255) {
                out->is_bad = 1;
                break;
            }
            put(out, &length, 1);
            put(out, record->Data.TXT.pStringArray[i], size);
        }
        break;
    default: return 0;
    }
    return !out->is_bad;
}

int indium_name_lookup(const char *name, uint16_t type, indium_name_record found, void *context) {
    PDNS_RECORD records = NULL;
    // The whole name as it is: this computer's own domain is not added.
    DNS_STATUS status = DnsQuery_UTF8(name, type, DNS_QUERY_STANDARD | DNS_QUERY_TREAT_AS_FQDN, NULL, &records, NULL);
    struct out *out = status == 0 ? malloc(sizeof(*out)) : NULL;
    if (out != NULL) {
        for (const DNS_RECORDA *record = (const DNS_RECORDA *) records; record != NULL; record = record->pNext) {
            // What a server adds to its answer. (What this computer knows itself is in no section.)
            if (record->Flags.S.Section == DnsSectionAuthority || record->Flags.S.Section == DnsSectionAddtional)
                continue;
            // An alias on the way to the answer: the answer is given for the name that was asked.
            if (record->wType != type && type != DNS_TYPE_ALL)
                continue;
            if (write_data(out, record))
                found(context, record->wType, record->dwTtl, out->bytes, out->size);
        }
        free(out);
    }
    if (records != NULL)
        DnsRecordListFree(records, DnsFreeRecordList);
    if (status == 0)
        return out != NULL ? 0 : 2;
    return status == DNS_ERROR_RCODE_NAME_ERROR ? 3 : status == DNS_INFO_NO_RECORDS ? 0 : 2;
}
#else
// Apple's systems have dnssd (LinuxNameServer.swift).
int indium_name_lookup(const char *name, uint16_t type, indium_name_record found, void *context) {
    (void) name, (void) type, (void) found, (void) context;
    return 2;
}
#endif
