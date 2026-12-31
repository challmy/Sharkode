import Foundation

enum RealtimeProtocol:String,Codable,CaseIterable {
    case qwen,openAI,gemini
    var title:String {
        switch self {
        case .qwen:return "千问实时"
        case .openAI:return "OpenAI Realtime"
        case .gemini:return "Gemini Live"
        }
    }
    var address:String {
        switch self {
        case .qwen:return "wss://dashscope.aliyuncs.com/api-ws/v1/realtime"
        case .openAI:return "wss://api.openai.com/v1/realtime"
        case .gemini:return "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        }
    }
    var suggestedModel:String {
        switch self {
        case .qwen:return "qwen3.8-omni-flash-realtime"
        case .openAI:return "gpt-realtime"
        case .gemini:return "gemini-live-1"
        }
    }
}

struct BailianProfile:Codable {
    static let storage="host.pilot.bailian.v1"
    static let mode="host.pilot.useBailian"
    static let preset="host.pilot.workspace"
    let provider:RealtimeProtocol
    let address:String
    let model:String
    let key:String
    let bearer:Bool
    enum CodingKeys:String,CodingKey { case provider, address="space", model, key, bearer }
    init(provider:RealtimeProtocol,address:String,model:String,key:String,bearer:Bool=false) {
        self.bearer=provider == .gemini && bearer
        self.provider=provider
        self.address=address.trimmingCharacters(in:.whitespacesAndNewlines)
        self.model=model.trimmingCharacters(in:.whitespacesAndNewlines)
        self.key=key.trimmingCharacters(in:.whitespacesAndNewlines)
    }
    init(from decoder:Decoder)throws {
        let c=try decoder.container(keyedBy:CodingKeys.self)
        let p=try c.decodeIfPresent(RealtimeProtocol.self,forKey:.provider) ?? .qwen
        self.init(provider:p,address:try c.decode(String.self,forKey:.address),
                  model:try c.decodeIfPresent(String.self,forKey:.model) ?? p.suggestedModel,
                  key:try c.decode(String.self,forKey:.key),bearer:try c.decodeIfPresent(Bool.self,forKey:.bearer) ?? false)
    }
    func rtcRequest() throws ->URLRequest? {
        guard provider == .qwen, model.lowercased().hasPrefix("qwen3.8-omni-") else{return nil}
        var r=try request()
        guard let url=r.url,var c=URLComponents(url:url,resolvingAgainstBaseURL:false),
              let host=c.host,host.hasSuffix(".cn-beijing.maas.aliyuncs.com"),c.port==nil,
              ["/api-ws/v1/realtime","/api/v1/webrtc/realtime"].contains(c.path) else{return nil}
        c.scheme="https";c.path="/api/v1/webrtc/realtime"
        r.url=c.url;r.httpMethod="POST";r.setValue("application/sdp",forHTTPHeaderField:"Content-Type")
        return r
    }
    func request() throws ->URLRequest {
        guard !model.isEmpty,model.utf8.count<=256,model.utf8.allSatisfy({33...126 ~= $0}) else {throw LabError("请填写有效的模型名称")}
        guard !key.isEmpty,key.utf8.allSatisfy({33...126 ~= $0}) else {throw LabError("请填写此服务的 API Key")}
        var raw=address
        if provider == .qwen,let id=LiveWire.workspace(address),let url=LiveWire.endpoint(id) {raw=url.absoluteString}
        guard var c=URLComponents(string:raw),["https","wss"].contains(c.scheme?.lowercased() ?? ""),
              let host=c.host,!host.isEmpty,c.user==nil,c.password==nil,c.fragment==nil,
              (c.queryItems ?? []).allSatisfy({ $0.name.lowercased()=="model" }) else {
            throw LabError("请使用 HTTPS 或 WSS 实时地址，密钥请单独填写")
        }
        c.scheme="wss"
        if c.path.isEmpty || c.path=="/" {c.path=URLComponents(string:provider.address)!.path}
        if provider == .openAI && ["/v1","/v1/"].contains(c.path) {c.path="/v1/realtime"}
        guard !c.path.hasSuffix("/chat/completions") else {throw LabError("请使用实时 WebSocket 接口，普通聊天接口无法接收连续语音")}
        c.queryItems=provider == .gemini ? nil:[URLQueryItem(name:"model",value:model)]
        c.percentEncodedQuery=c.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B")
        guard let url=c.url else {throw LabError("无法解析实时地址")}
        var r=URLRequest(url:url,timeoutInterval:15)
        if provider == .gemini && !bearer {r.setValue(key,forHTTPHeaderField:"x-goog-api-key")}
        else {r.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")}
        return r
    }
}

// One instance per socket. No desktop actions or credentials in the codec.
struct RealtimeCodec {
    typealias Object=LiveWire.Object
    let provider:RealtimeProtocol
    let model:String
    private var speech=""
    private var response=""
    private var voice=""
    private var names=[String:String]()
    private var pendingResults=[Object]()
    private var previous:Int?
    init(_ p:BailianProfile){provider=p.provider;model=p.model}

    // Convert continuous PCM16 from the phone to OpenAI's 24 kHz, retaining
    // the previous sample across packet boundaries. 2 input samples -> 3.
    private mutating func resample(_ bytes:Data)throws->String {
        guard bytes.count%4==0 else {throw LabError("实时语音采样不完整")}
        var out=Data(capacity:bytes.count*3/2)
        func append(_ n:Int){out.append(UInt8(truncatingIfNeeded:n));out.append(UInt8(truncatingIfNeeded:n>>8))}
        func sample(_ i:Int)->Int {Int(Int16(bitPattern:UInt16(bytes[i]) | UInt16(bytes[i+1])<<8))}
        for i in stride(from:0,to:bytes.count,by:4) {
            let a=sample(i),b=sample(i+2)
            append(((previous ?? a)+2*a)/3);append((2*a+b)/3);append(b)
            previous=b
        }
        return out.base64EncodedString()
    }
    mutating func outgoing(_ e:Object)throws->Object? {
        if provider == .qwen {return e}
        let google=provider == .gemini
        switch e["type"] as? String {
        case "session.update":
            guard let s=e["session"] as? Object,let text=s["instructions"] as? String,
                  let wrappers=s["tools"] as? [Object] else {throw LabError("缺少会话配置")}
            let functions=wrappers.compactMap{$0["function"] as? Object}
            if google {
                let declarations=functions.map { f -> Object in
                    var d=f
                    if let p=d["parameters"] as? Object,let props=p["properties"] as? Object,props.isEmpty {d.removeValue(forKey:"parameters")}
                    return d
                }
                let setup:Object=["model":model.hasPrefix("models/") ? model:"models/"+model,
                    "generationConfig":["responseModalities":["AUDIO"]],
                    "inputAudioTranscription":Object(),"outputAudioTranscription":Object(),
                    "systemInstruction":["parts":[["text":text]]],"tools":[["functionDeclarations":declarations]]]
                return ["setup":setup]
            }
            let input:Object=["format":["type":"audio/pcm","rate":24000] as Object,
                              "transcription":["model":"gpt-4o-mini-transcribe"],
                              "turn_detection":["type":"server_vad","silence_duration_ms":800] as Object]
            let session:Object=["type":"realtime","instructions":text,"output_modalities":["text"],
                "audio":["input":input],"tools":functions.map{$0.merging(["type":"function"]){_,new in new}}]
            return ["type":"session.update","session":session]
        case "input_audio_buffer.append":
            guard let data=e["audio"] as? String,let bytes=Data(base64Encoded:data) else {throw LabError("语音包无效")}
            if google {return ["realtimeInput":["audio":["mimeType":"audio/pcm;rate=16000","data":data]]]}
            return ["type":"input_audio_buffer.append","audio":try resample(bytes)]
        case "input_image_buffer.append":
            guard let data=e["image"] as? String else {throw LabError("缺少画面")}
            if google {return ["realtimeInput":["video":["mimeType":"image/jpeg","data":data]]]}
            let item:Object=["type":"message","role":"user","content":[["type":"input_image","image_url":"data:image/jpeg;base64,"+data]]]
            return ["type":"conversation.item.create","item":item]
        case "conversation.item.create" where google:
            guard let item=e["item"] as? Object,let id=item["call_id"] as? String,let name=names.removeValue(forKey:id),
                  let json=item["output"] as? String,let result=try JSONSerialization.jsonObject(with:Data(json.utf8)) as? Object
            else {throw LabError("工具回执缺少对应调用")}
            let reply:Object=["name":name,"id":id,"response":result]
            pendingResults.append(reply)
            guard names.isEmpty else{return nil}
            defer {pendingResults.removeAll()}
            return ["toolResponse":["functionResponses":pendingResults]]
        case "response.create" where google:
            // Gemini continues automatically on toolResponse.
            guard let detail=e["response"] as? Object,let text=detail["instructions"] as? String else{return nil}
            return ["realtimeInput":["text":text]]
        default:return e
        }
    }

    mutating func incoming(_ e:Object)throws->[Object] {
        guard provider == .gemini else{return [e]}
        if e["error"] != nil {return [["type":"error","error":e["error"]!]]}
        if e["setupComplete"] != nil {return [["type":"session.updated"]]}
        let content=e["serverContent"] as? Object ?? [:]
        var events=[Object]()
        let fragment=(content["inputTranscription"] as? Object)?["text"] as? String ?? ""
        let activity=(e["voiceActivity"] as? Object)?["voiceActivityType"] as? String
        if content["interrupted"] as? Bool == true || e["toolCallCancellation"] != nil || activity=="ACTIVITY_START" || !fragment.isEmpty {
            if voice.isEmpty {
                voice=UUID().uuidString;response="";speech="";names.removeAll();pendingResults.removeAll()
                events.append(["type":"input_audio_buffer.speech_started","item_id":voice])
            }
            speech+=fragment
        }
        let output=(content["outputTranscription"] as? Object)?["text"] as? String ?? ""
        let calls=(e["toolCall"] as? Object)?["functionCalls"] as? [Object] ?? []
        let done=content["turnComplete"] as? Bool == true
        guard !calls.isEmpty || !output.isEmpty || content["modelTurn"] != nil || (done && !response.isEmpty) else{return events}
        if !voice.isEmpty {
            events.append(["type":"input_audio_buffer.speech_stopped"])
            events.append(["type":"conversation.item.input_audio_transcription.completed","item_id":voice,"transcript":speech])
            voice="";speech=""
        }
        if response.isEmpty {
            response=UUID().uuidString
            events.append(["type":"response.created","response":["id":response]])
        }
        if !output.isEmpty {events.append(["type":"response.text.delta","response_id":response,"delta":output])}
        for f in calls {
            guard let name=f["name"] as? String,let id=f["id"] as? String else{throw LabError("实时工具调用缺少名称或编号")}
            let bytes=try JSONSerialization.data(withJSONObject:f["args"] ?? Object())
            names[id]=name
            events.append(["type":"response.function_call_arguments.done","response_id":response,"name":name,"call_id":id,"arguments":String(decoding:bytes,as:UTF8.self)])
        }
        if done || !calls.isEmpty {
            events.append(["type":"response.done","response":["id":response,"status":"completed"]])
            response=""
        }
        return events
    }
}
