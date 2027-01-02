#import "AWGateway.h"
#include <libxml/HTMLparser.h>

// Emit a new static document. Never copy upstream markup or arbitrary attributes.
static NSString *Escape(NSString *s) {
    s = [s stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    s = [s stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    s = [s stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    return [s stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
}

static NSString *Link(xmlNodePtr node, const char *attribute, NSURL *base) {
    xmlChar *raw = xmlGetProp(node, BAD_CAST attribute);
    if (!raw) return nil;
    NSString *value = [NSString stringWithUTF8String:(const char *)raw];
    xmlFree(raw);
    if (!value.length || value.length > 4096) return nil;
    NSURL *target = [NSURL URLWithString:value relativeToURL:base].absoluteURL;
    if (![target.host.lowercaseString isEqual:base.host.lowercaseString] && !AWLinkedSite(target)) return nil;
    NSString *route = AWRoute(target);
    return route ? Escape([route substringFromIndex:AW_ORIGIN.length]) : nil;
}

static void Render(xmlNodePtr node, NSURL *base, NSMutableString *out, int depth, int *budget) {
    if (depth > 48) return;
    for (; node && *budget > 0 && out.length < 1500000; node = node->next) {
        --*budget;
        @autoreleasepool {
            if (node->type == XML_TEXT_NODE && node->content) {
                NSString *s = [NSString stringWithUTF8String:(const char *)node->content];
                if (s) [out appendString:Escape(s)];
                continue;
            }
            if (node->type != XML_ELEMENT_NODE) continue;
            NSString *tag = [NSString stringWithUTF8String:(const char *)node->name];
            if ([@[@"head",@"script",@"style",@"form",@"iframe",@"svg",@"object",@"template",@"embed",@"canvas"] containsObject:tag]) continue;
            if ([tag isEqual:@"img"]) {
                NSString *src = Link(node, "src", base);
                if (src) [out appendFormat:@"<img src=\"%@\" alt=\"\">", src];
                continue;
            }
            if ([tag isEqual:@"br"] || [tag isEqual:@"hr"]) {
                [out appendFormat:@"<%@>",tag];
                continue;
            }
            BOOL keep = [@[@"p",@"h1",@"h2",@"h3",@"h4",@"h5",@"h6",@"div",@"article",@"section",
                @"ul",@"ol",@"li",@"blockquote",@"pre",@"code",@"em",@"strong",@"b",@"i",@"table",@"tr",@"td",@"th"] containsObject:tag];
            NSString *href = [tag isEqual:@"a"] ? Link(node,"href",base) : nil;
            if (href) [out appendFormat:@"<a href=\"%@\">",href];
            else if (keep) [out appendFormat:@"<%@>",tag];
            Render(node->children,base,out,depth+1,budget);
            if (keep || href) [out appendFormat:@"</%@>",tag];
        }
    }
}

NSString *AWReader(NSData *data, NSURL *base) {
    if (!data.length || data.length > 1024*1024 || !AWRoute(base)) return nil;
    htmlDocPtr doc = htmlReadMemory(data.bytes, (int)data.length, NULL, "UTF-8",
        HTML_PARSE_NONET | HTML_PARSE_RECOVER | HTML_PARSE_NOERROR | HTML_PARSE_NOWARNING);
    if (!doc) return nil;
    NSMutableString *out = [NSMutableString stringWithFormat:
        @"<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'>"
        "<title>%@ · AirWeb7</title><style>body{max-width:42em;margin:auto;padding:18px;font:18px/1.65 Helvetica;word-wrap:break-word;color:#17314b}"
        "img{max-width:100%%}pre{white-space:pre-wrap}a{color:#065dbc}nav{border-bottom:1px solid #ccd}</style>"
        "<nav><a href='/'>AirWeb7</a> · %@ · 只读 · <a href='/chat'>本地聊天</a></nav>",
        base.host,base.host];
    int budget = 30000;
    Render(xmlDocGetRootElement(doc),base,out,0,&budget);
    xmlFreeDoc(doc);
    return out;
}
