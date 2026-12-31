"""Test-only desktop IPC router. Forward mutations to a real isolated Codex owner."""
import json, socket, struct, time

def serve(root, tid, rpc):
    path = root/'local/ipc/ipc.sock'
    path.parent.mkdir(exist_ok=True)
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(str(path))
        server.listen()
        server.settimeout(10)
        (root/'ipc-ready').touch()
        mutations = []
        while len(mutations) < 4:
            conn,_ = server.accept()
            with conn, conn.makefile('rb') as inp:
                while header := inp.read(4):
                    frame=json.loads(inp.read(struct.unpack('<I',header)[0]))
                    method=frame['method']
                    params=frame['params']
                    if method=='initialize':
                        assert frame['sourceClientId']=='initializing-client'
                        result={'clientId':'phone'}
                    else:
                        assert frame['sourceClientId']=='phone' and params['conversationId']==tid
                        if method!='thread-owner-discovery': assert frame['targetClientId']=='desktop'
                        if method=='thread-owner-discovery':
                            result={'supportsUntrustedAppInput':True}
                        elif method=='thread-follower-load-complete-history':
                            result={'revision':1}
                        else:
                            mutations.append(method)
                            if method=='thread-follower-start-turn':
                                assert frame['version']==2 and params['turnStart']['context']['inheritThreadSettings']
                                if len(mutations)==4:
                                    assert params['turnStart']['request']['input'][-1]['text']=='lost reply'
                                    break
                                result=rpc('turn/start',**params['turnStart']['request'])['result']
                            elif method=='thread-follower-steer-turn':
                                assert params['restoreMessage']['cwd']==str(root)
                                result=rpc('turn/steer',threadId=tid,input=params['input'],
                                    clientUserMessageId=params['clientUserMessageId'],expectedTurnId=params['expectedTurnId'])['result']
                            else:
                                assert method=='thread-follower-interrupt-turn' and frame['version']==4
                                result=rpc('turn/interrupt',threadId=tid,turnId=params['expectedTurnId'])['result']
                    payload=json.dumps(dict(type='response',requestId=frame['requestId'],method=method,
                        resultType='success',handledByClientId='desktop',result=result)).encode()
                    conn.sendall(struct.pack('<I',len(payload)))
                    conn.sendall(payload)
            if len(mutations)!=3 or (root/'ipc-done').exists(): continue
            assert mutations==['thread-follower-steer-turn','thread-follower-start-turn','thread-follower-interrupt-turn']
            for _ in range(60):
                t=rpc('thread/read',threadId=tid,includeTurns=True)['result']['thread']
                if t['turns'][-1]['status']=='interrupted':break
                time.sleep(.05)
            assert t['turns'][-1]['status']=='interrupted'
            assert 'phone extra' in json.dumps(t)
            assert 'result' in rpc('turn/start',threadId=tid,input=[dict(type='text',text='desktop continues')])
            (root/'ipc-done').touch()
