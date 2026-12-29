{ Tests for tools/lanes_tool/lanes_core.pas, no window needed.
  Run:  bash tests/lanes_core_test.sh
  The HTTP part talks to small fake servers started inside this program. }
program lanes_core_test;

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  Classes, SysUtils, fpjson, jsonparser, fphttpserver, lanes_core;

var
  Failed: Integer = 0;
  Passed: Integer = 0;

procedure Check(const What: string; Cond: Boolean);
begin
  if Cond then
  begin
    Inc(Passed);
    WriteLn('ok   ', What);
  end
  else
  begin
    Inc(Failed);
    WriteLn('FAIL ', What);
  end;
end;

{ ---------- a fake llama-server ---------- }
type
  TFake = class(TThread)
  private
    FServer: TFPHTTPServer;
  public
    Mode: string;          { 'a', 'b', 'loading', 'empty-length' }
    Last: string;          { last request body }
    constructor Create(APort: Word; const AMode: string);
    destructor Destroy; override;
    procedure Handle(Sender: TObject; var Req: TFPHTTPConnectionRequest;
      var Resp: TFPHTTPConnectionResponse);
    procedure Execute; override;
    procedure Stop;
  end;

constructor TFake.Create(APort: Word; const AMode: string);
begin
  Mode := AMode;
  FServer := TFPHTTPServer.Create(nil);
  FServer.Port := APort;
  FServer.Threaded := False;
  FServer.OnRequest := @Handle;
  inherited Create(False);
end;

destructor TFake.Destroy;
begin
  FServer.Free;
  inherited Destroy;
end;

procedure TFake.Handle(Sender: TObject; var Req: TFPHTTPConnectionRequest;
  var Resp: TFPHTTPConnectionResponse);
var
  Txt: string;
begin
  Resp.ContentType := 'application/json';
  if Req.URI = '/health' then
  begin
    if Mode = 'loading' then
    begin
      Resp.Code := 503;
      Resp.Content := '{"error":{"message":"Loading model"}}';
    end
    else
      Resp.Content := '{"status":"ok"}';
    Exit;
  end;
  Last := Req.Content;
  if Mode = 'empty-length' then
  begin
    Resp.Content :=
      '{"choices":[{"finish_reason":"length","message":{"role":"assistant",' +
      '"content":"","reasoning_content":"Thinking Process: ..."}}]}';
    Exit;
  end;
  { the reply names the lane and echoes the start of the last message }
  Txt := '<think>hidden notes</think>' + UpperCase(Mode) + ' answer';
  Resp.Content := '{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":' +
    TJSONString.Create(Txt).AsJSON + '}}]}';
end;

procedure TFake.Execute;
begin
  try
    FServer.Active := True;   { blocks until Active := False }
  except
  end;
end;

procedure TFake.Stop;
begin
  FServer.Active := False;
end;

{ ---------- log catcher ---------- }
type
  TCatcher = class
    Text: string;
    procedure Log(const S: string);
  end;

procedure TCatcher.Log(const S: string);
begin
  Text := Text + S + LineEnding;
end;

{ ---------- tests ---------- }
procedure TestStripThink;
begin
  Check('StripThink removes a block', StripThink('<think>x</think>Hello') = 'Hello');
  Check('StripThink removes a multi-line block',
    StripThink('<think>a' + LineEnding + 'b</think>' + LineEnding + 'Hi') = 'Hi');
  Check('StripThink keeps plain text', StripThink('Plain text') = 'Plain text');
  Check('StripThink drops an unclosed block', StripThink('Hi<think>never closed') = 'Hi');
  Check('StripThink handles an orphan closing tag', StripThink('notes</think>Answer') = 'Answer');
end;

procedure TestLanesJson;
var
  L: TLaneArray;
  J: string;
begin
  { the exact shape llm_lanes.sh writes, including the lone comma line }
  J := '[' + LineEnding +
    '  {"name":"chat","preset":"my-chat-hebrew","model":"Qwen3.5-9B-Q4_K_M.gguf","device":"gpu","port":8180,"base_url":"http://127.0.0.1:8180","style":"openai","context":8192,"pid":101}' + LineEnding +
    ',' + LineEnding +
    '  {"name":"hebrew","preset":"my-chat-hebrew","model":"DictaLM.gguf","device":"cpu","port":8190,"base_url":"http://127.0.0.1:8190","style":"openai","context":4096,"pid":102}' + LineEnding +
    LineEnding + ']';
  L := ParseLanesJson(J);
  Check('lanes.json: two lanes', Length(L) = 2);
  if Length(L) = 2 then
  begin
    Check('lanes.json: name', L[0].Name = 'chat');
    Check('lanes.json: device and port', (L[1].Device = 'cpu') and (L[1].Port = 8190));
    Check('lanes.json: base url', L[0].BaseUrl = 'http://127.0.0.1:8180');
    Check('lanes.json: context and pid', (L[0].Context = 8192) and (L[1].Pid = 102));
  end;
  Check('lanes.json: empty list', Length(ParseLanesJson('[' + LineEnding + LineEnding + ']')) = 0);
  Check('lanes.json: garbage is ignored', Length(ParseLanesJson('not json')) = 0);
end;

procedure TestBody;
var
  M: TJSONArray;
  O: TChatOptions;
  B: TJSONData;
  S: string;
begin
  M := NewMessages('system', 'Be brief.');
  try
    AddMessage(M, 'user', 'Hi "there"');
    O := DefaultChatOptions;
    O.NoThink := True;
    S := BuildChatBody(M, O);
    B := GetJSON(S);
    try
      Check('body: two messages', B.FindPath('messages').Count = 2);
      Check('body: quotes survive', B.FindPath('messages[1].content').AsString = 'Hi "there"');
      Check('body: enable_thinking false', B.FindPath('chat_template_kwargs.enable_thinking').AsBoolean = False);
      Check('body: not streaming', B.FindPath('stream').AsBoolean = False);
    finally
      B.Free;
    end;
    O.NoThink := False;
    B := GetJSON(BuildChatBody(M, O));
    try
      Check('body: no enable_thinking when thinking is allowed',
        B.FindPath('chat_template_kwargs.enable_thinking') = nil);
    finally
      B.Free;
    end;
  finally
    M.Free;
  end;
end;

procedure TestReply;
var
  Fin: string;
begin
  Check('reply: content', ExtractReply('{"choices":[{"finish_reason":"stop","message":{"content":"<think>x</think>Hi"}}]}', Fin) = 'Hi');
  Check('reply: finish reason', Fin = 'stop');
  Check('reply: empty content, length',
    (ExtractReply('{"choices":[{"finish_reason":"length","message":{"content":"","reasoning_content":"..."}}]}', Fin) = '') and (Fin = 'length'));
  Check('reply: garbage gives empty', ExtractReply('oops', Fin) = '');
end;

procedure TestSettings;
var
  S, T: TSettings;
begin
  S := DefaultSettings;
  Check('settings: dark is the default theme', S.Theme = 'dark');
  S.ModelDir := '/data/models';
  S.GpuPort0 := 9100;
  S.Lang := 'he';
  S.Rocm := True;
  SaveSettings(S);
  LoadSettings(T);
  Check('settings: round trip', (T.ModelDir = '/data/models') and (T.GpuPort0 = 9100) and (T.Lang = 'he') and T.Rocm);
end;

procedure TestNetwork;
var
  A, B, Ld, E: TFake;
  O: TChatOptions;
  L: TLane;
  C: TCatcher;
  M: TJSONArray;
  R: string;
  Raised: Boolean;
begin
  A := TFake.Create(18971, 'a');
  B := TFake.Create(18972, 'b');
  Ld := TFake.Create(18973, 'loading');
  E := TFake.Create(18974, 'empty-length');
  C := TCatcher.Create;
  try
    Sleep(600);   { let the servers start }
    O := DefaultChatOptions;
    O.TimeoutMs := 5000;

    L.BaseUrl := 'http://127.0.0.1:18971';
    Check('health: ready', LaneHealth(L, 2000) = 'ready');
    L.BaseUrl := 'http://127.0.0.1:18973';
    Check('health: loading (503)', LaneHealth(L, 2000) = 'loading');
    L.BaseUrl := 'http://127.0.0.1:18999';
    Check('health: down', LaneHealth(L, 1000) = 'down');

    M := NewMessages('user', 'hello');
    try
      R := ChatCall('http://127.0.0.1:18971', M, O);
    finally
      M.Free;
    end;
    Check('chat: reply without thinking text', R = 'A answer');
    Check('chat: request asked for no thinking', Pos('enable_thinking', A.Last) > 0);

    Raised := False;
    M := NewMessages('user', 'hello');
    try
      try
        ChatCall('http://127.0.0.1:18974', M, O);
      except
        on Ex: EChat do Raised := Pos('ran out of tokens', Ex.Message) > 0;
      end;
    finally
      M.Free;
    end;
    Check('chat: clear error when a model only thinks', Raised);

    Raised := False;
    M := NewMessages('user', 'hello');
    try
      try
        ChatCall('http://127.0.0.1:18999', M, O);
      except
        on Ex: EChat do Raised := True;
      end;
    finally
      M.Free;
    end;
    Check('chat: error when the server is down', Raised);

    C.Text := '';
    R := DuoRelay('http://127.0.0.1:18971', 'http://127.0.0.1:18972', 'q', 'Translate.', O, @C.Log);
    Check('relay: final text comes from B', R = 'B answer');
    Check('relay: log has both parts', (Pos('A answer', C.Text) > 0) and (Pos('B answer', C.Text) > 0));
    Check('relay: B got A''s answer and the instruction',
      (Pos('A answer', B.Last) > 0) and (Pos('Translate.', B.Last) > 0));

    C.Text := '';
    R := DuoReview('http://127.0.0.1:18971', 'http://127.0.0.1:18972', 'q', O, @C.Log);
    Check('review: A writes the final text', R = 'A answer');
    Check('review: B reviewed A''s answer', Pos('Answer: A answer', B.Last) > 0);
    Check('review: A saw the feedback', Pos('B answer', A.Last) > 0);

    C.Text := '';
    DuoChat('http://127.0.0.1:18971', 'http://127.0.0.1:18972', 'topic', 2, O, @C.Log);
    Check('chat duo: four turns logged', (Pos('Round 1 - A', C.Text) > 0) and (Pos('Round 2 - B', C.Text) > 0));
  finally
    C.Free;
    A.Terminate; B.Terminate; Ld.Terminate; E.Terminate;
    { the servers stop when the program ends }
  end;
end;

procedure TestScript;
var
  S: TSettings;
  P: TStringList;
  Script: string;
  Out_: string;
begin
  Script := GetEnvironmentVariable('LANES_SCRIPT');
  if (Script = '') or not FileExists(Script) then
  begin
    WriteLn('skip script tests (set LANES_SCRIPT to scripts/llm_lanes.sh)');
    Exit;
  end;
  S := DefaultSettings;
  S.ScriptPath := Script;
  P := ListPresets(S);
  try
    Check('script: presets listed', P.Count >= 18);
    Check('script: description kept', Pos('Qwen3 14B', P.Values['hybrid-main-helper']) > 0);
    Check('script: custom preset names present', P.IndexOfName('my-chat-hebrew') >= 0);
  finally
    P.Free;
  end;
  S.StateDir := GetTempDir + 'lanes_core_test_state';
  Check('script: status runs', RunLanesScript(S, ['status'], Out_) = 0);
  Check('script: status says no lanes', Pos('no lanes', Out_) > 0);
end;

begin
  TestStripThink;
  TestLanesJson;
  TestBody;
  TestReply;
  TestSettings;
  TestNetwork;
  TestScript;
  WriteLn;
  WriteLn(Passed, ' passed, ', Failed, ' failed');
  if Failed > 0 then Halt(1);
  Halt(0);   { Halt, so the fake servers do not keep the program alive }
end.
