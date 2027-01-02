#import "AVSpeechInternal.h"

static NSString *NormalizeLlmUrl(NSString *rawUrl) {
    NSString *url = Trim(rawUrl);
    while ([url hasSuffix:@"/"]) url = [url substringToIndex:url.length - 1];
    if (!url.length) return @"https://api.deepseek.com/chat/completions";
    if ([url.lowercaseString hasSuffix:@"/chat/completions"]) return url;
    return [url stringByAppendingString:@"/chat/completions"];
}

static BOOL RequiresCloudLlmKey(NSURL *url) {
    NSString *host = url.host.lowercaseString ?: @"";
    if (!host.length) return NO;
    NSArray *domains = @[@"deepseek.com", @"openai.com", @"siliconflow.cn", @"siliconflow.com",
                         @"groq.com", @"openrouter.ai", @"aliyuncs.com", @"baidubce.com",
                         @"volces.com", @"zhipuai.cn", @"moonshot.cn"];
    for (NSString *dom in domains) {
        if ([host isEqual:dom] || [host hasSuffix:[@"." stringByAppendingString:dom]]) return YES;
    }
    return NO;
}

NSDictionary *AVAssist(NSDictionary *config, NSString *prompt, NSArray *history, NSString *key, NSURL *source,
                       NSInteger timeout, NSDictionary *plain) {
    AirVoiceTlsRequest *llm = [AirVoiceTlsRequest new];
    llm.url = NormalizeLlmUrl(Option(config, @[@"llmUrl",@"llm_url"], @"https://api.deepseek.com"));
    // Never forward the ASR credential to another provider.
    NSString *llmKey = Trim(Replace(Option(config, @[@"llmApiKey",@"llm_api_key"], @""), @"(?i)^Bearer\\s+", @""));
    NSURL *target = [NSURL URLWithString:llm.url];
    if (!llmKey.length && source && target.host.length &&
        [[target.scheme lowercaseString] isEqual:[source.scheme lowercaseString]] &&
        [[target.host lowercaseString] isEqual:[source.host lowercaseString]] &&
        target.port.integerValue == source.port.integerValue) {
        llmKey = Trim(Replace(key ?: @"", @"(?i)^Bearer\\s+", @""));
    }
    if (!llmKey.length && RequiresCloudLlmKey(target)) return plain;

    NSString *sysPrompt = Option(config, @[@"systemPrompt",@"system_prompt"],
        @"你是一个运行在 iOS 设备上的智能语音助手。请用简洁自然、口语化的语言直接回答，不要输出多余的Markdown代码块围栏。");
    NSMutableArray *messages = [NSMutableArray array];
    [messages addObject:@{@"role":@"system", @"content":sysPrompt}];
    if ([history isKindOfClass:NSArray.class]) {
        for (id item in history) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSString *role = item[@"role"];
            NSString *content = item[@"content"];
            if ([role isKindOfClass:NSString.class] && [content isKindOfClass:NSString.class] && content.length) {
                [messages addObject:@{@"role":role, @"content":content}];
            }
        }
    }
    [messages addObject:@{@"role":@"user", @"content":prompt}];

    NSDictionary *body = @{
        @"model":Option(config, @[@"llmModel",@"llm_model"], @"deepseek-flash"),
        @"stream":@NO,
        @"messages":messages
    };
    llm.bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
    id choices = Post(llm, llmKey, timeout)[@"choices"];
    id first = [choices isKindOfClass:NSArray.class] ? [choices firstObject] : nil;
    if (![first isKindOfClass:NSDictionary.class]) return plain;
    id message = first[@"message"];
    NSString *answer = Trim([message isKindOfClass:NSDictionary.class] ? message[@"content"] : first[@"text"]);
    if (!answer.length) return plain;
    NSMutableDictionary *out = [plain isKindOfClass:NSDictionary.class] ? [plain mutableCopy] : [NSMutableDictionary dictionary];
    out[@"status"] = @"ok";
    out[@"text"] = answer;
    return out;
}
