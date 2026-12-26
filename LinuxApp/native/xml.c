// libindiumxml.so: XML for the core (indium_xml.h), by libxml2. See ../scripts/build-xml.sh.
#include "../../Packages/DMKit/Sources/CIndiumXML/indium_xml.h"
#include <libxml/parser.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>

struct reader {
    void *to;
    void (*began)(void *, const char *, const char *const *);
    void (*text)(void *, const char *, size_t);
    void (*ended)(void *, const char *);
    xmlParserCtxtPtr context;
};

/// "name", or "prefix:name".
static char *whole(const xmlChar *prefix, const xmlChar *name) {
    size_t before = prefix ? strlen((const char *)prefix) + 1 : 0, length = strlen((const char *)name);
    char *text = malloc(before + length + 1);
    if (!text) return NULL;
    if (before) { memcpy(text, prefix, before - 1); text[before - 1] = ':'; }
    memcpy(text + before, name, length + 1);
    return text;
}

static void began(void *data, const xmlChar *name, const xmlChar *prefix, const xmlChar *uri, int spaces, const xmlChar **space, int count, int defaulted, const xmlChar **attribute) {
    struct reader *reader = data;
    // Of each attribute: its name, prefix, namespace, and where its value begins and ends.
    char **words = calloc((size_t)count * 2 + 1, sizeof *words), *element = whole(prefix, name);
    bool all = words && element;
    for (int i = 0; all && i < count; i++, attribute += 5) {
        words[i * 2] = whole(attribute[1], attribute[0]);
        words[i * 2 + 1] = strndup((const char *)attribute[3], (size_t)(attribute[4] - attribute[3]));
        all = words[i * 2] && words[i * 2 + 1];
    }
    if (all) reader->began(reader->to, element, (const char *const *)words);
    else xmlStopParser(reader->context);
    for (int i = 0; words && i < count * 2; i++) free(words[i]);
    free(words);
    free(element);
}

static void ended(void *data, const xmlChar *name, const xmlChar *prefix, const xmlChar *uri) {
    struct reader *reader = data;
    char *element = whole(prefix, name);
    if (element) reader->ended(reader->to, element);
    else xmlStopParser(reader->context);
    free(element);
}

static void text(void *data, const xmlChar *text, int length) {
    struct reader *reader = data;
    reader->text(reader->to, (const char *)text, (size_t)length);
}

__attribute__((visibility("default")))
bool indium_xml_read(const char *data, size_t length, void *to, void (*start)(void *, const char *, const char *const *), void (*words)(void *, const char *, size_t), void (*end)(void *, const char *)) {
    if (length > INT_MAX) return false;
    struct reader reader = {to, start, words, end, NULL};
    // No function for entities: only XML's own five are known, and nothing is fetched or read.
    xmlSAXHandler handler = {.initialized = XML_SAX2_MAGIC, .startElementNs = began, .endElementNs = ended, .characters = text, .ignorableWhitespace = text, .cdataBlock = text};
    xmlParserCtxtPtr context = reader.context = xmlNewSAXParserCtxt(&handler, &reader);
    if (!context) return false;
    // (NOENT: "&amp;" in an attribute comes as "&", not as "&#38;".)
    xmlDocPtr document = xmlCtxtReadMemory(context, data, (int)length, NULL, NULL, XML_PARSE_NONET | XML_PARSE_NOENT | XML_PARSE_NOERROR | XML_PARSE_NOWARNING);
    bool good = !(xmlCtxtGetStatus(context) & (XML_STATUS_NOT_WELL_FORMED | XML_STATUS_CATASTROPHIC_ERROR));
    if (document) xmlFreeDoc(document);
    xmlFreeParserCtxt(context);
    return good;
}
