{ lanes_core - the logic of Lanes Tool, with no window code in it.

  What it does
    * keeps the settings (where llm_lanes.sh is, where the models are, ports)
    * runs llm_lanes.sh to start and stop groups of models ("lanes")
    * reads the lane list that llm_lanes.sh writes (lanes.json) and checks
      whether each lane answers
    * talks to a lane through the OpenAI chat API that llama-server offers
    * makes two lanes work together: relay, review and chat (the same three
      modes as llm_duo.sh)

  Because there is no LCL here, the unit can be tested with fpc alone
  (see tests/lanes_core_test.sh).

  Licence: Apache License 2.0, like AI Cockpit. }
unit lanes_core;

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, fpjson, jsonparser, fphttpclient, process;

type
  { one running (or recorded) llama-server }
  TLane = record
    Name: string;       { role name from the preset, e.g. "chat" }
    Preset: string;     { preset it was started from }
    Model: string;      { model file name }
    Device: string;     { "gpu" or "cpu" }
    BaseUrl: string;    { http://127.0.0.1:8180 }
    Port: Integer;
    Context: Integer;
    Pid: Integer;
  end;
  TLaneArray = array of TLane;

  TSettings = record
    ScriptPath: string;   { path of llm_lanes.sh }
    ModelDir: string;     { folder searched for *.gguf }
    LlamaServer: string;  { llama-server binary; empty = from PATH }
    StateDir: string;     { where llm_lanes.sh keeps pid, log and lanes.json }
    GpuPort0: Integer;
    CpuPort0: Integer;
    Rocm: Boolean;        { export HSA_OVERRIDE_GFX_VERSION=10.3.0 }
    Lang: string;         { en, he, es }
    Theme: string;        { dark, light }
  end;

  TChatOptions = record
    Temp: Double;
    MaxTok: Integer;
    NoThink: Boolean;     { send chat_template_kwargs enable_thinking=false }
    TimeoutMs: Integer;
  end;

  { receives progress text, e.g. "===== A =====" followed by the answer }
  TLogProc = procedure(const S: string) of object;

  EChat = class(Exception);

{ ---- settings ---- }
function DefaultSettings: TSettings;
function SettingsFile: string;
procedure LoadSettings(var S: TSettings);
procedure SaveSettings(const S: TSettings);
function DefaultChatOptions: TChatOptions;

{ ---- lanes ---- }
function ParseLanesJson(const Json: string): TLaneArray;
function LoadLanes(const S: TSettings): TLaneArray;
{ 'ready', 'loading' or 'down' }
function LaneHealth(const L: TLane; TimeoutMs: Integer = 1500): string;
{ runs "bash llm_lanes.sh <args>"; returns the exit code, the text in Output }
function RunLanesScript(const S: TSettings; const Args: array of string;
  out Output: string): Integer;
{ presets as "name=description" lines }
function ListPresets(const S: TSettings): TStringList;

{ ---- chat ---- }
function StripThink(const T: string): string;
function NewMessages(const Role, Text: string): TJSONArray;
procedure AddMessage(A: TJSONArray; const Role, Text: string);
function BuildChatBody(Messages: TJSONArray; const O: TChatOptions): string;
function ExtractReply(const Response: string; out FinishReason: string): string;
{ one request; raises EChat with a readable message }
function ChatCall(const BaseUrl: string; Messages: TJSONArray;
  const O: TChatOptions): string;

{ ---- two lanes together ---- }
function DuoRelay(const UrlA, UrlB, Prompt, Instruction: string;
  const O: TChatOptions; Log: TLogProc): string;
function DuoReview(const UrlA, UrlB, Prompt: string;
  const O: TChatOptions; Log: TLogProc): string;
procedure DuoChat(const UrlA, UrlB, Topic: string; Rounds: Integer;
  const O: TChatOptions; Log: TLogProc);

implementation

{ ===================== settings ===================== }

function DefaultSettings: TSettings;
begin
  Result.ScriptPath := GetUserDir + 'scripts' + DirectorySeparator + 'llm_lanes.sh';
  Result.ModelDir := GetUserDir + 'models';
  Result.LlamaServer := '';
  Result.StateDir := '/tmp/llm_lanes';
  Result.GpuPort0 := 8180;
  Result.CpuPort0 := 8190;
  Result.Rocm := False;
  Result.Lang := 'en';
  Result.Theme := 'dark';   { dark is the default; the toolbar button switches }
end;

function SettingsFile: string;
begin
  Result := IncludeTrailingPathDelimiter(GetAppConfigDir(False)) + 'settings.json';
end;

function DefaultChatOptions: TChatOptions;
begin
  Result.Temp := 0.7;
  Result.MaxTok := 1500;
  Result.NoThink := True;
  Result.TimeoutMs := 600000;
end;

procedure LoadSettings(var S: TSettings);
var
  Sl: TStringList;
  D: TJSONData;
  O: TJSONObject;
begin
  S := DefaultSettings;
  if not FileExists(SettingsFile) then Exit;
  Sl := TStringList.Create;
  try
    try
      Sl.LoadFromFile(SettingsFile);
      D := GetJSON(Sl.Text);
    except
      Exit;   { a broken file means: use the defaults }
    end;
    try
      if D.JSONType <> jtObject then Exit;
      O := TJSONObject(D);
      S.ScriptPath := O.Get('script_path', S.ScriptPath);
      S.ModelDir := O.Get('model_dir', S.ModelDir);
      S.LlamaServer := O.Get('llama_server', S.LlamaServer);
      S.StateDir := O.Get('state_dir', S.StateDir);
      S.GpuPort0 := O.Get('gpu_port0', S.GpuPort0);
      S.CpuPort0 := O.Get('cpu_port0', S.CpuPort0);
      S.Rocm := O.Get('rocm', S.Rocm);
      S.Lang := O.Get('lang', S.Lang);
      S.Theme := O.Get('theme', S.Theme);
    finally
      D.Free;
    end;
  finally
    Sl.Free;
  end;
end;

procedure SaveSettings(const S: TSettings);
var
  O: TJSONObject;
  Sl: TStringList;
begin
  ForceDirectories(ExtractFileDir(SettingsFile));
  O := TJSONObject.Create;
  Sl := TStringList.Create;
  try
    O.Add('script_path', S.ScriptPath);
    O.Add('model_dir', S.ModelDir);
    O.Add('llama_server', S.LlamaServer);
    O.Add('state_dir', S.StateDir);
    O.Add('gpu_port0', S.GpuPort0);
    O.Add('cpu_port0', S.CpuPort0);
    O.Add('rocm', S.Rocm);
    O.Add('lang', S.Lang);
    O.Add('theme', S.Theme);
    Sl.Text := O.FormatJSON;
    Sl.SaveToFile(SettingsFile);
  finally
    Sl.Free;
    O.Free;
  end;
end;

{ ===================== lanes ===================== }

function ParseLanesJson(const Json: string): TLaneArray;
var
  D: TJSONData;
  A: TJSONArray;
  O: TJSONObject;
  I, N: Integer;
begin
  Result := nil;
  if Trim(Json) = '' then Exit;
  try
    D := GetJSON(Json);
  except
    Exit;
  end;
  try
    if D.JSONType <> jtArray then Exit;
    A := TJSONArray(D);
    N := 0;
    SetLength(Result, A.Count);
    for I := 0 to A.Count - 1 do
    begin
      if A.Items[I].JSONType <> jtObject then Continue;
      O := TJSONObject(A.Items[I]);
      Result[N].Name := O.Get('name', '');
      Result[N].Preset := O.Get('preset', '');
      Result[N].Model := O.Get('model', '');
      Result[N].Device := O.Get('device', '');
      Result[N].BaseUrl := O.Get('base_url', '');
      Result[N].Port := O.Get('port', 0);
      Result[N].Context := O.Get('context', 0);
      Result[N].Pid := O.Get('pid', 0);
      Inc(N);
    end;
    SetLength(Result, N);
  finally
    D.Free;
  end;
end;

function LoadLanes(const S: TSettings): TLaneArray;
var
  Sl: TStringList;
  F: string;
begin
  Result := nil;
  F := IncludeTrailingPathDelimiter(S.StateDir) + 'lanes.json';
  if not FileExists(F) then Exit;
  Sl := TStringList.Create;
  try
    try
      Sl.LoadFromFile(F);
    except
      Exit;
    end;
    Result := ParseLanesJson(Sl.Text);
  finally
    Sl.Free;
  end;
end;

function LaneHealth(const L: TLane; TimeoutMs: Integer): string;
var
  C: TFPHTTPClient;
begin
  Result := 'down';
  if L.BaseUrl = '' then Exit;
  C := TFPHTTPClient.Create(nil);
  try
    C.IOTimeout := TimeoutMs;
    C.ConnectTimeout := TimeoutMs;
    try
      C.Get(L.BaseUrl + '/health');
      Result := 'ready';
    except
      on E: EHTTPClient do
        { llama-server answers 503 while the model is still loading }
        if C.ResponseStatusCode = 503 then Result := 'loading';
      on E: Exception do Result := 'down';
    end;
  finally
    C.Free;
  end;
end;

function RunLanesScript(const S: TSettings; const Args: array of string;
  out Output: string): Integer;
var
  P: TProcess;
  I: Integer;
  Buf: array[0..4095] of Byte;
  N: LongInt;
  Ms: TMemoryStream;

  procedure SetEnv(const K, V: string);
  begin
    P.Environment.Values[K] := V;
  end;

begin
  Output := '';
  P := TProcess.Create(nil);
  Ms := TMemoryStream.Create;
  try
    P.Executable := '/bin/bash';
    P.Parameters.Add(S.ScriptPath);
    for I := Low(Args) to High(Args) do P.Parameters.Add(Args[I]);
    { start from this program's environment, then add the settings }
    for I := 1 to GetEnvironmentVariableCount do
      P.Environment.Add(GetEnvironmentString(I));
    SetEnv('MODEL_DIR', S.ModelDir);
    SetEnv('LANES_STATE', S.StateDir);
    SetEnv('GPU_PORT0', IntToStr(S.GpuPort0));
    SetEnv('CPU_PORT0', IntToStr(S.CpuPort0));
    if S.LlamaServer <> '' then SetEnv('LLAMA_SERVER', S.LlamaServer);
    if S.Rocm then SetEnv('ROCM', '1');
    P.Options := [poUsePipes, poStderrToOutPut];
    P.Execute;
    { read while the script runs, otherwise a full pipe would block it }
    while P.Running or (P.Output.NumBytesAvailable > 0) do
    begin
      N := P.Output.Read(Buf, SizeOf(Buf));
      if N > 0 then Ms.Write(Buf, N) else Sleep(20);
    end;
    P.WaitOnExit;
    SetLength(Output, Ms.Size);
    if Ms.Size > 0 then
    begin
      Ms.Position := 0;
      Ms.Read(Output[1], Ms.Size);
    end;
    Result := P.ExitCode;
  finally
    Ms.Free;
    P.Free;
  end;
end;

function ListPresets(const S: TSettings): TStringList;
var
  Out_, Line, Name: string;
  Sl: TStringList;
  I: Integer;
begin
  Result := TStringList.Create;
  RunLanesScript(S, ['list'], Out_);
  Sl := TStringList.Create;
  try
    Sl.Text := Out_;
    { the script prints: preset name, then "    description" on the next line }
    I := 0;
    while I < Sl.Count do
    begin
      Line := Sl[I];
      if (Line <> '') and (Line[1] <> ' ') then
      begin
        Name := Trim(Line);
        if (I + 1 < Sl.Count) and (Copy(Sl[I + 1], 1, 1) = ' ') then
        begin
          Result.Add(Name + '=' + Trim(Sl[I + 1]));
          Inc(I);
        end
        else
          Result.Add(Name + '=');
      end;
      Inc(I);
    end;
  finally
    Sl.Free;
  end;
end;

{ ===================== chat ===================== }

{ remove <think> ... </think> blocks, then leading blank space }
function StripThink(const T: string): string;
var
  P, Q: Integer;
  R: string;
begin
  R := T;
  repeat
    P := Pos('<think>', R);
    if P = 0 then Break;
    Q := Pos('</think>', R);
    if Q > P then
      Delete(R, P, Q + Length('</think>') - P)
    else
      Delete(R, P, Length(R));   { an unclosed block: drop the rest }
  until False;
  { an orphan closing tag (the opening one was part of the template) }
  P := Pos('</think>', R);
  if P > 0 then Delete(R, 1, P + Length('</think>') - 1);
  Result := TrimLeft(R);
end;

function NewMessages(const Role, Text: string): TJSONArray;
begin
  Result := TJSONArray.Create;
  AddMessage(Result, Role, Text);
end;

procedure AddMessage(A: TJSONArray; const Role, Text: string);
var
  O: TJSONObject;
begin
  O := TJSONObject.Create;
  O.Add('role', Role);
  O.Add('content', Text);
  A.Add(O);
end;

function BuildChatBody(Messages: TJSONArray; const O: TChatOptions): string;
var
  B, K: TJSONObject;
begin
  B := TJSONObject.Create;
  try
    B.Add('model', 'local');
    B.Add('messages', Messages.Clone);
    B.Add('temperature', O.Temp);
    B.Add('max_tokens', O.MaxTok);
    B.Add('stream', False);
    K := TJSONObject.Create;
    if O.NoThink then K.Add('enable_thinking', False);
    B.Add('chat_template_kwargs', K);
    Result := B.AsJSON;
  finally
    B.Free;
  end;
end;

function ExtractReply(const Response: string; out FinishReason: string): string;
var
  D: TJSONData;
  C: TJSONData;
begin
  Result := '';
  FinishReason := '';
  try
    D := GetJSON(Response);
  except
    Exit;
  end;
  try
    C := D.FindPath('choices[0].message.content');
    if (C <> nil) and (C.JSONType = jtString) then Result := C.AsString;
    C := D.FindPath('choices[0].finish_reason');
    if (C <> nil) and (C.JSONType = jtString) then FinishReason := C.AsString;
  finally
    D.Free;
  end;
  Result := StripThink(Result);
end;

function ChatCall(const BaseUrl: string; Messages: TJSONArray;
  const O: TChatOptions): string;
var
  C: TFPHTTPClient;
  Body, Resp, Fin: string;
begin
  C := TFPHTTPClient.Create(nil);
  try
    C.IOTimeout := O.TimeoutMs;
    C.ConnectTimeout := 5000;
    C.AddHeader('Content-Type', 'application/json');
    Body := BuildChatBody(Messages, O);
    C.RequestBody := TStringStream.Create(Body);
    try
      try
        Resp := C.Post(BaseUrl + '/v1/chat/completions');
      except
        on E: Exception do
          raise EChat.CreateFmt('Request to %s failed: %s', [BaseUrl, E.Message]);
      end;
    finally
      C.RequestBody.Free;
      C.RequestBody := nil;
    end;
  finally
    C.Free;
  end;
  Result := ExtractReply(Resp, Fin);
  if Result = '' then
  begin
    if Fin = 'length' then
      raise EChat.CreateFmt('%s ran out of tokens while thinking. Turn thinking off or raise the token limit.', [BaseUrl])
    else
      raise EChat.CreateFmt('No answer from %s: %s', [BaseUrl, Copy(Resp, 1, 300)]);
  end;
end;

{ ===================== two lanes together ===================== }

procedure Say(Log: TLogProc; const S: string);
begin
  if Assigned(Log) then Log(S);
end;

function DuoRelay(const UrlA, UrlB, Prompt, Instruction: string;
  const O: TChatOptions; Log: TLogProc): string;
var
  M: TJSONArray;
  Ans: string;
begin
  M := NewMessages('user', Prompt);
  try
    Ans := ChatCall(UrlA, M, O);
  finally
    M.Free;
  end;
  Say(Log, '===== A =====' + LineEnding + Ans);
  M := NewMessages('system', Instruction);
  try
    AddMessage(M, 'user', Ans);
    Result := ChatCall(UrlB, M, O);
  finally
    M.Free;
  end;
  Say(Log, '===== B (' + Instruction + ') =====' + LineEnding + Result);
end;

function DuoReview(const UrlA, UrlB, Prompt: string;
  const O: TChatOptions; Log: TLogProc): string;
var
  M: TJSONArray;
  Ans, Rev: string;
begin
  M := NewMessages('user', Prompt);
  try
    Ans := ChatCall(UrlA, M, O);
  finally
    M.Free;
  end;
  Say(Log, '===== A: first answer =====' + LineEnding + Ans);

  M := NewMessages('system',
    'You are a strict reviewer. List concrete mistakes, gaps or unclear parts ' +
    'of the answer. Be brief. If it is fine, say OK.');
  try
    AddMessage(M, 'user', 'Question: ' + Prompt + LineEnding + LineEnding + 'Answer: ' + Ans);
    Rev := ChatCall(UrlB, M, O);
  finally
    M.Free;
  end;
  Say(Log, '===== B: review =====' + LineEnding + Rev);

  M := NewMessages('user', Prompt);
  try
    AddMessage(M, 'assistant', Ans);
    AddMessage(M, 'user', 'A reviewer wrote this feedback:' + LineEnding + Rev +
      LineEnding + LineEnding +
      'Rewrite your answer and fix the problems. If the feedback says OK, repeat your answer.');
    Result := ChatCall(UrlA, M, O);
  finally
    M.Free;
  end;
  Say(Log, '===== A: revised answer =====' + LineEnding + Result);
end;

procedure DuoChat(const UrlA, UrlB, Topic: string; Rounds: Integer;
  const O: TChatOptions; Log: TLogProc);
var
  HA, HB: TJSONArray;
  R: Integer;
  A, B: string;
begin
  { each side keeps its own history; A speaks first }
  HA := NewMessages('system',
    'You are Alice. You are talking with Bob about a topic. Reply in at most ' +
    'four sentences and move the discussion forward.');
  HB := NewMessages('system',
    'You are Bob. You are talking with Alice about a topic. Reply in at most ' +
    'four sentences and move the discussion forward.');
  try
    AddMessage(HA, 'user', 'Topic: ' + Topic + '. Please start the conversation.');
    for R := 1 to Rounds do
    begin
      A := ChatCall(UrlA, HA, O);
      Say(Log, Format('===== Round %d - A =====', [R]) + LineEnding + A);
      AddMessage(HA, 'assistant', A);
      AddMessage(HB, 'user', A);
      B := ChatCall(UrlB, HB, O);
      Say(Log, Format('===== Round %d - B =====', [R]) + LineEnding + B);
      AddMessage(HB, 'assistant', B);
      AddMessage(HA, 'user', B);
    end;
  finally
    HA.Free;
    HB.Free;
  end;
end;

end.
