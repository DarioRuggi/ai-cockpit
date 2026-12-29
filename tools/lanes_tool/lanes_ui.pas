{ lanes_ui - the window of Lanes Tool.

  The whole window is built in code (no .lfm file), so the project is easy to
  read, diff and rebuild. Slow work (starting models, asking a model, checking
  health) runs in a worker thread and reports back to the window with
  Synchronize, so the window never freezes.

  Looks: dark by default, a button switches to light. Status is shown with a
  word and a symbol (● ◐ ○), never with colour alone.

  Licence: Apache License 2.0, like AI Cockpit. }
unit lanes_ui;

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Forms, Controls, Graphics, Dialogs, StdCtrls, ExtCtrls,
  ComCtrls, Spin, fpjson, jsonparser, lanes_core, lanes_i18n;

type
  TWorkKind = (wkRefresh, wkScript, wkChat, wkDuo);

  TMainForm = class;

  { one background job }
  TWorker = class(TThread)
  private
    FForm: TMainForm;
    FLogText: string;
    procedure DoDone;
    procedure DoLog;
    procedure WLog(const S: string);
  protected
    procedure Execute; override;
  public
    Kind: TWorkKind;
    Settings: TSettings;
    Args: TStringList;
    Url, UrlB: string;
    MsgJson: string;
    Prompt, Instruction: string;
    Mode, Rounds: Integer;
    Opt: TChatOptions;
    { results }
    Lanes: TLaneArray;
    Health: array of string;
    OutText, Reply, Err: string;
    ExitCode: Integer;
    constructor Create(AForm: TMainForm; AKind: TWorkKind);
    destructor Destroy; override;
    procedure Detach;
  end;

  TMainForm = class(TForm)
  private
    FSet: TSettings;
    FLanes: TLaneArray;
    FChat: TJSONArray;
    FWorkers: TList;
    FRefreshBusy, FScriptBusy, FChatBusy, FDuoBusy: Boolean;
    FLaneUrls: TStringList;
    FTopSeq: Integer;
    FPresetNames: TStringList;
    FPresetDescs: TStringList;   { name=description, same order as the list box }
    { controls }
    TopPanel: TPanel;
    TitleLbl: TLabel;
    LangBox: TComboBox;
    ThemeBtn: TButton;
    Pages: TPageControl;
    tsLanes, tsChat, tsDuo, tsSettings: TTabSheet;
    LogLbl: TLabel;
    LogMemo: TMemo;
    Timer: TTimer;
    { lanes tab }
    PresetLbl: TLabel;
    PresetBox: TComboBox;
    StartBtn, StopBtn, RefreshBtn: TButton;
    DescLbl: TLabel;
    Grid: TListView;
    EmptyLbl: TLabel;
    { chat tab }
    ChatLaneLbl: TLabel;
    ChatLaneBox: TComboBox;
    ChatNoThink: TCheckBox;
    ChatClearBtn, ChatSendBtn: TButton;
    ChatMemo, ChatInput: TMemo;
    { duo tab }
    DuoALbl, DuoBLbl, DuoModeLbl, DuoRoundsLbl, DuoInstrLbl, DuoPromptLbl: TLabel;
    DuoABox, DuoBBox, DuoModeBox: TComboBox;
    DuoRounds: TSpinEdit;
    DuoNoThink: TCheckBox;
    DuoInstr: TEdit;
    DuoPrompt, DuoOut: TMemo;
    DuoRunBtn: TButton;
    { settings tab }
    SetScript, SetModels, SetLlama, SetState: TEdit;
    SetLbl: array[0..3] of TLabel;
    SetGPort, SetCPort: TSpinEdit;
    SetGPortLbl, SetCPortLbl: TLabel;
    SetRocm: TCheckBox;
    SetSaveBtn: TButton;

    procedure BuildUI;
    procedure ApplyLang;
    procedure ApplyTheme;
    procedure PaintControl(C: TControl; Bg, Panel, Fg: TColor);
    procedure LoadPresetList;
    procedure UpdateLaneBoxes;
    procedure StartRefresh;
    procedure Log(const S: string);
    procedure StartScript(const Args: array of string; const What: string);
    function MakeWorker(AKind: TWorkKind): TWorker;
    function NextTop: Integer;
    function FlowPanel(AParent: TWinControl): TFlowPanel;
    function NewLabel(AParent: TWinControl): TLabel;
    function NewButton(AParent: TWinControl; AHandler: TNotifyEvent): TButton;
    function NewCombo(AParent: TWinControl): TComboBox;
    function CurrentOptions(NoThink: Boolean): TChatOptions;
    function UrlOf(Box: TComboBox): string;
    { events }
    procedure TimerTick(Sender: TObject);
    procedure LangChange(Sender: TObject);
    procedure ThemeClick(Sender: TObject);
    procedure PresetChange(Sender: TObject);
    procedure StartClick(Sender: TObject);
    procedure StopClick(Sender: TObject);
    procedure RefreshClick(Sender: TObject);
    procedure ChatSendClick(Sender: TObject);
    procedure ChatClearClick(Sender: TObject);
    procedure DuoRunClick(Sender: TObject);
    procedure SaveClick(Sender: TObject);
    procedure FormClosing(Sender: TObject; var CloseAction: TCloseAction);
  public
    constructor Create(TheOwner: TComponent); override;
    destructor Destroy; override;
    procedure WorkerDone(W: TWorker);
    procedure WorkerLog(W: TWorker; const S: string);
  end;

var
  MainForm: TMainForm;

implementation

{ ===================== worker ===================== }

constructor TWorker.Create(AForm: TMainForm; AKind: TWorkKind);
begin
  FForm := AForm;
  Kind := AKind;
  Args := TStringList.Create;
  FreeOnTerminate := True;
  inherited Create(True);
end;

destructor TWorker.Destroy;
begin
  Args.Free;
  inherited Destroy;
end;

procedure TWorker.Detach;
begin
  FForm := nil;
end;

procedure TWorker.DoDone;
begin
  if Assigned(FForm) then FForm.WorkerDone(Self);
end;

procedure TWorker.DoLog;
begin
  if Assigned(FForm) then FForm.WorkerLog(Self, FLogText);
end;

procedure TWorker.WLog(const S: string);
begin
  FLogText := S;
  Synchronize(@DoLog);
end;

procedure TWorker.Execute;
var
  M: TJSONArray;
  D: TJSONData;
  I: Integer;
  A: array of string;
begin
  try
    case Kind of
      wkRefresh:
        begin
          Lanes := LoadLanes(Settings);
          SetLength(Health, Length(Lanes));
          for I := 0 to High(Lanes) do Health[I] := LaneHealth(Lanes[I]);
        end;
      wkScript:
        begin
          SetLength(A, Args.Count);
          for I := 0 to Args.Count - 1 do A[I] := Args[I];
          ExitCode := RunLanesScript(Settings, A, OutText);
        end;
      wkChat:
        begin
          D := GetJSON(MsgJson);
          try
            M := TJSONArray(D);
            Reply := ChatCall(Url, M, Opt);
          finally
            D.Free;
          end;
        end;
      wkDuo:
        case Mode of
          0: DuoRelay(Url, UrlB, Prompt, Instruction, Opt, @WLog);
          1: DuoReview(Url, UrlB, Prompt, Opt, @WLog);
        else
          DuoChat(Url, UrlB, Prompt, Rounds, Opt, @WLog);
        end;
    end;
  except
    on E: Exception do Err := E.Message;
  end;
  Synchronize(@DoDone);
end;

{ ===================== form: building ===================== }

constructor TMainForm.Create(TheOwner: TComponent);
begin
  { no .lfm file: the window is built by hand }
  inherited CreateNew(TheOwner);
  FWorkers := TList.Create;
  FLaneUrls := TStringList.Create;
  FPresetNames := TStringList.Create;
  FPresetDescs := TStringList.Create;
  FChat := TJSONArray.Create;
  LoadSettings(FSet);
  SetLang(FSet.Lang);
  Caption := 'Lanes Tool';
  Width := 960;
  Height := 700;
  Position := poScreenCenter;
  OnClose := @FormClosing;
  BuildUI;
  ApplyLang;
  ApplyTheme;
  LoadPresetList;
  Timer := TTimer.Create(Self);
  Timer.Interval := 3000;
  Timer.OnTimer := @TimerTick;
  StartRefresh;
end;

destructor TMainForm.Destroy;
begin
  FChat.Free;
  FPresetNames.Free;
  FPresetDescs.Free;
  FLaneUrls.Free;
  FWorkers.Free;
  inherited Destroy;
end;

procedure TMainForm.FormClosing(Sender: TObject; var CloseAction: TCloseAction);
var
  I: Integer;
begin
  { running jobs must not call back into a window that is gone }
  Timer.Enabled := False;
  for I := 0 to FWorkers.Count - 1 do TWorker(FWorkers[I]).Detach;
  FWorkers.Clear;
end;

function TMainForm.NextTop: Integer;
begin
  { controls with Align = alTop stack in the order of their Top }
  Inc(FTopSeq, 50);
  Result := FTopSeq;
end;

function TMainForm.FlowPanel(AParent: TWinControl): TFlowPanel;
begin
  Result := TFlowPanel.Create(Self);
  Result.Parent := AParent;
  Result.Top := NextTop;
  Result.Align := alTop;
  Result.AutoSize := True;
  Result.BevelOuter := bvNone;
  Result.FlowStyle := fsLeftRightTopBottom;
  Result.BorderSpacing.Around := 4;
end;

function TMainForm.NewLabel(AParent: TWinControl): TLabel;
begin
  Result := TLabel.Create(Self);
  Result.Parent := AParent;
  Result.Layout := tlCenter;
  Result.BorderSpacing.Around := 4;
end;

function TMainForm.NewButton(AParent: TWinControl; AHandler: TNotifyEvent): TButton;
begin
  Result := TButton.Create(Self);
  Result.Parent := AParent;
  Result.AutoSize := True;
  Result.BorderSpacing.Around := 4;
  Result.OnClick := AHandler;
end;

function TMainForm.NewCombo(AParent: TWinControl): TComboBox;
begin
  Result := TComboBox.Create(Self);
  Result.Parent := AParent;
  Result.Style := csDropDownList;
  Result.Width := 220;
  Result.BorderSpacing.Around := 4;
end;

procedure TMainForm.BuildUI;
var
  F: TFlowPanel;
  P: TPanel;
  Col: TListColumn;
  E: TEdit;
  K: Integer;
begin
  { ---- top bar ---- }
  TopPanel := TPanel.Create(Self);
  TopPanel.Parent := Self;
  TopPanel.Align := alTop;
  TopPanel.Height := 44;
  TopPanel.BevelOuter := bvNone;
  TitleLbl := TLabel.Create(Self);
  TitleLbl.Parent := TopPanel;
  TitleLbl.Left := 12;
  TitleLbl.Top := 10;
  TitleLbl.Font.Size := 14;
  TitleLbl.Font.Style := [fsBold];
  ThemeBtn := TButton.Create(Self);
  ThemeBtn.Parent := TopPanel;
  ThemeBtn.Align := alRight;
  ThemeBtn.AutoSize := True;
  ThemeBtn.BorderSpacing.Around := 8;
  ThemeBtn.OnClick := @ThemeClick;
  LangBox := TComboBox.Create(Self);
  LangBox.Parent := TopPanel;
  LangBox.Align := alRight;
  LangBox.Style := csDropDownList;
  LangBox.Width := 110;
  LangBox.BorderSpacing.Around := 8;
  LangBox.Items.Add('English');
  LangBox.Items.Add('עברית');
  LangBox.Items.Add('Español');
  if FSet.Lang = 'he' then LangBox.ItemIndex := 1
  else if FSet.Lang = 'es' then LangBox.ItemIndex := 2
  else LangBox.ItemIndex := 0;
  LangBox.OnChange := @LangChange;

  { ---- log at the bottom ---- }
  LogMemo := TMemo.Create(Self);
  LogMemo.Parent := Self;
  LogMemo.Align := alBottom;
  LogMemo.Height := 120;
  LogMemo.ReadOnly := True;
  LogMemo.ScrollBars := ssAutoVertical;
  LogLbl := TLabel.Create(Self);
  LogLbl.Parent := Self;
  LogLbl.Align := alBottom;
  LogLbl.BorderSpacing.Left := 8;

  { ---- pages ---- }
  Pages := TPageControl.Create(Self);
  Pages.Parent := Self;
  Pages.Align := alClient;
  tsLanes := TTabSheet.Create(Pages); tsLanes.PageControl := Pages;
  tsChat := TTabSheet.Create(Pages); tsChat.PageControl := Pages;
  tsDuo := TTabSheet.Create(Pages); tsDuo.PageControl := Pages;
  tsSettings := TTabSheet.Create(Pages); tsSettings.PageControl := Pages;

  { ---- lanes tab ---- }
  F := FlowPanel(tsLanes);
  PresetLbl := NewLabel(F);
  PresetBox := NewCombo(F);
  PresetBox.Width := 280;
  PresetBox.OnChange := @PresetChange;
  StartBtn := NewButton(F, @StartClick);
  StopBtn := NewButton(F, @StopClick);
  RefreshBtn := NewButton(F, @RefreshClick);
  DescLbl := TLabel.Create(Self);
  DescLbl.Parent := tsLanes;
  DescLbl.Top := NextTop;
  DescLbl.Align := alTop;
  DescLbl.WordWrap := True;
  DescLbl.BorderSpacing.Around := 8;
  Grid := TListView.Create(Self);
  Grid.Parent := tsLanes;
  Grid.Align := alClient;
  Grid.ViewStyle := vsReport;
  Grid.ReadOnly := True;
  Grid.RowSelect := True;
  Grid.BorderSpacing.Around := 4;
  Col := Grid.Columns.Add; Col.Width := 110;
  Col := Grid.Columns.Add; Col.Width := 80;
  Col := Grid.Columns.Add; Col.Width := 70;
  Col := Grid.Columns.Add; Col.Width := 110;
  Col := Grid.Columns.Add; Col.Width := 360;
  Col := Grid.Columns.Add; Col.Width := 80;
  EmptyLbl := TLabel.Create(Self);
  EmptyLbl.Parent := tsLanes;
  EmptyLbl.Top := NextTop;
  EmptyLbl.Align := alBottom;
  EmptyLbl.BorderSpacing.Around := 8;

  { ---- chat tab ---- }
  F := FlowPanel(tsChat);
  ChatLaneLbl := NewLabel(F);
  ChatLaneBox := NewCombo(F);
  ChatNoThink := TCheckBox.Create(Self);
  ChatNoThink.Parent := F;
  ChatNoThink.Checked := True;
  ChatNoThink.BorderSpacing.Around := 4;
  ChatClearBtn := NewButton(F, @ChatClearClick);
  P := TPanel.Create(Self);
  P.Parent := tsChat;
  P.Align := alBottom;
  P.Height := 90;
  P.BevelOuter := bvNone;
  ChatSendBtn := TButton.Create(Self);
  ChatSendBtn.Parent := P;
  ChatSendBtn.Align := alRight;
  ChatSendBtn.Width := 100;
  ChatSendBtn.BorderSpacing.Around := 4;
  ChatSendBtn.OnClick := @ChatSendClick;
  ChatInput := TMemo.Create(Self);
  ChatInput.Parent := P;
  ChatInput.Align := alClient;
  ChatInput.BorderSpacing.Around := 4;
  ChatInput.ScrollBars := ssAutoVertical;
  ChatMemo := TMemo.Create(Self);
  ChatMemo.Parent := tsChat;
  ChatMemo.Align := alClient;
  ChatMemo.ReadOnly := True;
  ChatMemo.ScrollBars := ssAutoVertical;
  ChatMemo.BorderSpacing.Around := 4;

  { ---- duo tab ---- }
  F := FlowPanel(tsDuo);
  DuoALbl := NewLabel(F);
  DuoABox := NewCombo(F);
  DuoBLbl := NewLabel(F);
  DuoBBox := NewCombo(F);
  F := FlowPanel(tsDuo);
  DuoModeLbl := NewLabel(F);
  DuoModeBox := NewCombo(F);
  DuoModeBox.Width := 340;
  DuoRoundsLbl := NewLabel(F);
  DuoRounds := TSpinEdit.Create(Self);
  DuoRounds.Parent := F;
  DuoRounds.MinValue := 1;
  DuoRounds.MaxValue := 20;
  DuoRounds.Value := 3;
  DuoRounds.Width := 60;
  DuoRounds.BorderSpacing.Around := 4;
  DuoNoThink := TCheckBox.Create(Self);
  DuoNoThink.Parent := F;
  DuoNoThink.Checked := True;
  DuoNoThink.BorderSpacing.Around := 4;
  DuoInstrLbl := TLabel.Create(Self);
  DuoInstrLbl.Parent := tsDuo;
  DuoInstrLbl.Top := NextTop;
  DuoInstrLbl.Align := alTop;
  DuoInstrLbl.BorderSpacing.Around := 4;
  DuoInstr := TEdit.Create(Self);
  DuoInstr.Parent := tsDuo;
  DuoInstr.Top := NextTop;
  DuoInstr.Align := alTop;
  DuoInstr.BorderSpacing.Around := 4;
  DuoPromptLbl := TLabel.Create(Self);
  DuoPromptLbl.Parent := tsDuo;
  DuoPromptLbl.Top := NextTop;
  DuoPromptLbl.Align := alTop;
  DuoPromptLbl.BorderSpacing.Around := 4;
  DuoPrompt := TMemo.Create(Self);
  DuoPrompt.Parent := tsDuo;
  DuoPrompt.Top := NextTop;
  DuoPrompt.Align := alTop;
  DuoPrompt.Height := 80;
  DuoPrompt.BorderSpacing.Around := 4;
  DuoPrompt.ScrollBars := ssAutoVertical;
  F := FlowPanel(tsDuo);
  DuoRunBtn := NewButton(F, @DuoRunClick);
  DuoOut := TMemo.Create(Self);
  DuoOut.Parent := tsDuo;
  DuoOut.Align := alClient;
  DuoOut.ReadOnly := True;
  DuoOut.ScrollBars := ssAutoVertical;
  DuoOut.BorderSpacing.Around := 4;

  { ---- settings tab ---- }
  { a label above each edit, stacked from the top }
  for K := 0 to 3 do
  begin
    SetLbl[K] := TLabel.Create(Self);
    SetLbl[K].Parent := tsSettings;
    SetLbl[K].Top := NextTop;
    SetLbl[K].Align := alTop;
    SetLbl[K].BorderSpacing.Around := 6;
    E := TEdit.Create(Self);
    E.Parent := tsSettings;
    E.Top := NextTop;
    E.Align := alTop;
    E.BorderSpacing.Left := 6;
    E.BorderSpacing.Right := 6;
    case K of
      0: begin SetScript := E; E.Text := FSet.ScriptPath; end;
      1: begin SetModels := E; E.Text := FSet.ModelDir; end;
      2: begin SetLlama := E; E.Text := FSet.LlamaServer; end;
      3: begin SetState := E; E.Text := FSet.StateDir; end;
    end;
  end;
  F := FlowPanel(tsSettings);
  SetGPortLbl := NewLabel(F);
  SetGPort := TSpinEdit.Create(Self);
  SetGPort.Parent := F; SetGPort.MinValue := 1024; SetGPort.MaxValue := 65000;
  SetGPort.Value := FSet.GpuPort0; SetGPort.Width := 90; SetGPort.BorderSpacing.Around := 4;
  SetCPortLbl := NewLabel(F);
  SetCPort := TSpinEdit.Create(Self);
  SetCPort.Parent := F; SetCPort.MinValue := 1024; SetCPort.MaxValue := 65000;
  SetCPort.Value := FSet.CpuPort0; SetCPort.Width := 90; SetCPort.BorderSpacing.Around := 4;
  F := FlowPanel(tsSettings);
  SetRocm := TCheckBox.Create(Self);
  SetRocm.Parent := F;
  SetRocm.Checked := FSet.Rocm;
  SetRocm.BorderSpacing.Around := 4;
  F := FlowPanel(tsSettings);
  SetSaveBtn := NewButton(F, @SaveClick);
end;

{ ===================== form: texts and colours ===================== }

procedure TMainForm.ApplyLang;
var
  Keep: Integer;
begin
  SetLang(FSet.Lang);
  if FSet.Lang = 'he' then BiDiMode := bdRightToLeft else BiDiMode := bdLeftToRight;
  TitleLbl.Caption := Tr('title');
  ThemeBtn.Caption := Tr('theme');
  tsLanes.Caption := Tr('tab_lanes');
  tsChat.Caption := Tr('tab_chat');
  tsDuo.Caption := Tr('tab_duo');
  tsSettings.Caption := Tr('tab_settings');
  LogLbl.Caption := Tr('log');
  PresetLbl.Caption := Tr('preset');
  StartBtn.Caption := Tr('start');
  StopBtn.Caption := Tr('stop');
  RefreshBtn.Caption := Tr('refresh');
  Grid.Columns[0].Caption := Tr('col_name');
  Grid.Columns[1].Caption := Tr('col_device');
  Grid.Columns[2].Caption := Tr('col_port');
  Grid.Columns[3].Caption := Tr('col_health');
  Grid.Columns[4].Caption := Tr('col_model');
  Grid.Columns[5].Caption := Tr('col_ctx');
  ChatLaneLbl.Caption := Tr('lane');
  ChatNoThink.Caption := Tr('nothink');
  ChatClearBtn.Caption := Tr('clear');
  ChatSendBtn.Caption := Tr('send');
  DuoALbl.Caption := Tr('lane_a');
  DuoBLbl.Caption := Tr('lane_b');
  DuoModeLbl.Caption := Tr('mode');
  Keep := DuoModeBox.ItemIndex;
  DuoModeBox.Items.Clear;
  DuoModeBox.Items.Add(Tr('mode_relay'));
  DuoModeBox.Items.Add(Tr('mode_review'));
  DuoModeBox.Items.Add(Tr('mode_chat'));
  if Keep < 0 then Keep := 0;
  DuoModeBox.ItemIndex := Keep;
  DuoRoundsLbl.Caption := Tr('rounds');
  DuoNoThink.Caption := Tr('nothink');
  DuoInstrLbl.Caption := Tr('instruction');
  DuoPromptLbl.Caption := Tr('prompt');
  if DuoInstr.Text = '' then DuoInstr.Text := Tr('instruction_default');
  DuoRunBtn.Caption := Tr('run');
  SetLbl[0].Caption := Tr('set_script');
  SetLbl[1].Caption := Tr('set_models');
  SetLbl[2].Caption := Tr('set_llama');
  SetLbl[3].Caption := Tr('set_state');
  SetGPortLbl.Caption := Tr('set_gport');
  SetCPortLbl.Caption := Tr('set_cport');
  SetRocm.Caption := Tr('set_rocm');
  SetSaveBtn.Caption := Tr('save');
  EmptyLbl.Caption := Tr('no_lanes');
  EmptyLbl.Visible := Length(FLanes) = 0;
  StartRefresh;
end;

procedure TMainForm.PaintControl(C: TControl; Bg, Panel, Fg: TColor);
var
  I: Integer;
begin
  C.Font.Color := Fg;
  if C is TWinControl then
  begin
    if C is TComboBox then
    begin
      { drop-down lists keep the system colours, so the text stays readable }
      C.Color := clDefault;
      C.Font.Color := clDefault;
    end
    else if (C is TEdit) or (C is TMemo) or (C is TListView) or
       (C is TSpinEdit) then
      C.Color := Panel
    else
      C.Color := Bg;
    for I := 0 to TWinControl(C).ControlCount - 1 do
      PaintControl(TWinControl(C).Controls[I], Bg, Panel, Fg);
  end;
end;

procedure TMainForm.ApplyTheme;
var
  Bg, Panel, Fg: TColor;
begin
  if FSet.Theme = 'light' then
  begin
    Bg := RGBToColor(243, 245, 250);
    Panel := RGBToColor(255, 255, 255);
    Fg := RGBToColor(20, 27, 46);
  end
  else
  begin
    Bg := RGBToColor(14, 21, 34);
    Panel := RGBToColor(22, 32, 58);
    Fg := RGBToColor(230, 235, 245);
  end;
  Color := Bg;
  PaintControl(Self, Bg, Panel, Fg);
end;

{ ===================== form: helpers ===================== }

procedure TMainForm.Log(const S: string);
begin
  LogMemo.Lines.Add(FormatDateTime('hh:nn:ss', Now) + '  ' + S);
end;

function TMainForm.CurrentOptions(NoThink: Boolean): TChatOptions;
begin
  Result := DefaultChatOptions;
  Result.NoThink := NoThink;
end;

function TMainForm.UrlOf(Box: TComboBox): string;
begin
  Result := '';
  if (Box.ItemIndex >= 0) and (Box.ItemIndex < FLaneUrls.Count) then
    Result := FLaneUrls[Box.ItemIndex];
end;

function TMainForm.MakeWorker(AKind: TWorkKind): TWorker;
begin
  Result := TWorker.Create(Self, AKind);
  Result.Settings := FSet;
  FWorkers.Add(Result);
end;

procedure TMainForm.LoadPresetList;
var
  L: TStringList;
  I: Integer;
begin
  PresetBox.Items.Clear;
  FPresetNames.Clear;
  FPresetDescs.Clear;
  if not FileExists(FSet.ScriptPath) then
  begin
    DescLbl.Caption := Tr('script_missing');
    Exit;
  end;
  L := ListPresets(FSet);
  try
    FPresetDescs.Text := L.Text;
    for I := 0 to L.Count - 1 do
    begin
      FPresetNames.Add(L.Names[I]);
      PresetBox.Items.Add(L.Names[I]);
    end;
    if PresetBox.Items.Count > 0 then
    begin
      PresetBox.ItemIndex := 0;
      PresetChange(nil);
    end;
  finally
    L.Free;
  end;
end;

procedure TMainForm.PresetChange(Sender: TObject);
begin
  DescLbl.Caption := '';
  if PresetBox.ItemIndex < 0 then Exit;
  DescLbl.Caption := FPresetDescs.Values[PresetBox.Text];
end;

procedure TMainForm.UpdateLaneBoxes;
var
  Boxes: array[0..2] of TComboBox;
  Keep: array[0..2] of string;
  I, J: Integer;
begin
  Boxes[0] := ChatLaneBox; Boxes[1] := DuoABox; Boxes[2] := DuoBBox;
  for I := 0 to 2 do Keep[I] := Boxes[I].Text;
  FLaneUrls.Clear;
  for I := 0 to 2 do Boxes[I].Items.Clear;
  for J := 0 to High(FLanes) do
  begin
    FLaneUrls.Add(FLanes[J].BaseUrl);
    for I := 0 to 2 do
      Boxes[I].Items.Add(Format('%s (%s, %d)', [FLanes[J].Name, FLanes[J].Device, FLanes[J].Port]));
  end;
  for I := 0 to 2 do
  begin
    Boxes[I].ItemIndex := Boxes[I].Items.IndexOf(Keep[I]);
    if (Boxes[I].ItemIndex < 0) and (Boxes[I].Items.Count > 0) then
      Boxes[I].ItemIndex := 0;
  end;
  if (DuoBBox.Items.Count > 1) and (DuoBBox.ItemIndex = DuoABox.ItemIndex) and (Keep[2] = '') then
    DuoBBox.ItemIndex := 1;
end;

{ ===================== form: actions ===================== }

procedure TMainForm.StartRefresh;
var
  W: TWorker;
begin
  if FRefreshBusy then Exit;
  FRefreshBusy := True;
  W := MakeWorker(wkRefresh);
  W.Start;
end;

procedure TMainForm.StartScript(const Args: array of string; const What: string);
var
  W: TWorker;
  I: Integer;
begin
  if FScriptBusy then begin Log(Tr('busy')); Exit; end;
  if not FileExists(FSet.ScriptPath) then begin Log(Tr('script_missing')); Exit; end;
  FScriptBusy := True;
  StartBtn.Enabled := False;
  StopBtn.Enabled := False;
  Log(What);
  W := MakeWorker(wkScript);
  for I := Low(Args) to High(Args) do W.Args.Add(Args[I]);
  W.Start;
end;

procedure TMainForm.TimerTick(Sender: TObject);
begin
  StartRefresh;
end;

procedure TMainForm.LangChange(Sender: TObject);
begin
  case LangBox.ItemIndex of
    1: FSet.Lang := 'he';
    2: FSet.Lang := 'es';
  else
    FSet.Lang := 'en';
  end;
  { switch the default instruction too, but keep what the user typed }
  if (DuoInstr.Text = Tr('instruction_default')) or (DuoInstr.Text = '') then DuoInstr.Text := '';
  ApplyLang;
  SaveSettings(FSet);
end;

procedure TMainForm.ThemeClick(Sender: TObject);
begin
  if FSet.Theme = 'light' then FSet.Theme := 'dark' else FSet.Theme := 'light';
  ApplyTheme;
  SaveSettings(FSet);
end;

procedure TMainForm.StartClick(Sender: TObject);
begin
  if PresetBox.ItemIndex < 0 then Exit;
  StartScript(['start', PresetBox.Text], Tr('starting') + ' ' + PresetBox.Text + '…');
end;

procedure TMainForm.StopClick(Sender: TObject);
begin
  StartScript(['stop'], Tr('stopping'));
end;

procedure TMainForm.RefreshClick(Sender: TObject);
begin
  StartRefresh;
end;

procedure TMainForm.ChatClearClick(Sender: TObject);
begin
  FChat.Clear;
  ChatMemo.Clear;
end;

procedure TMainForm.ChatSendClick(Sender: TObject);
var
  W: TWorker;
  Txt: string;
begin
  if FChatBusy then begin Log(Tr('busy')); Exit; end;
  Txt := Trim(ChatInput.Text);
  if Txt = '' then Exit;
  if UrlOf(ChatLaneBox) = '' then begin Log(Tr('pick_two')); Exit; end;
  AddMessage(FChat, 'user', Txt);
  ChatMemo.Lines.Add(Tr('you') + ': ' + Txt);
  ChatMemo.Lines.Add('… ' + Tr('waiting'));
  ChatInput.Clear;
  FChatBusy := True;
  ChatSendBtn.Enabled := False;
  W := MakeWorker(wkChat);
  W.Url := UrlOf(ChatLaneBox);
  W.MsgJson := FChat.AsJSON;
  W.Opt := CurrentOptions(ChatNoThink.Checked);
  W.Start;
end;

procedure TMainForm.DuoRunClick(Sender: TObject);
var
  W: TWorker;
begin
  if FDuoBusy then begin Log(Tr('busy')); Exit; end;
  if (UrlOf(DuoABox) = '') or (UrlOf(DuoBBox) = '') or (Trim(DuoPrompt.Text) = '') then
  begin
    Log(Tr('pick_two'));
    Exit;
  end;
  DuoOut.Clear;
  FDuoBusy := True;
  DuoRunBtn.Enabled := False;
  W := MakeWorker(wkDuo);
  W.Url := UrlOf(DuoABox);
  W.UrlB := UrlOf(DuoBBox);
  W.Mode := DuoModeBox.ItemIndex;
  W.Rounds := DuoRounds.Value;
  W.Prompt := Trim(DuoPrompt.Text);
  W.Instruction := DuoInstr.Text;
  if W.Instruction = '' then W.Instruction := Tr('instruction_default');
  W.Opt := CurrentOptions(DuoNoThink.Checked);
  W.Start;
end;

procedure TMainForm.SaveClick(Sender: TObject);
begin
  FSet.ScriptPath := Trim(SetScript.Text);
  FSet.ModelDir := Trim(SetModels.Text);
  FSet.LlamaServer := Trim(SetLlama.Text);
  FSet.StateDir := Trim(SetState.Text);
  FSet.GpuPort0 := SetGPort.Value;
  FSet.CpuPort0 := SetCPort.Value;
  FSet.Rocm := SetRocm.Checked;
  SaveSettings(FSet);
  Log(Tr('saved'));
  LoadPresetList;
  StartRefresh;
end;

{ ===================== results from the workers ===================== }

procedure TMainForm.WorkerLog(W: TWorker; const S: string);
begin
  DuoOut.Lines.Add(S);
  DuoOut.Lines.Add('');
end;

procedure TMainForm.WorkerDone(W: TWorker);
var
  I: Integer;
  It: TListItem;
  Txt: string;
begin
  FWorkers.Remove(W);
  case W.Kind of
    wkRefresh:
      begin
        FRefreshBusy := False;
        FLanes := W.Lanes;
        Grid.Items.BeginUpdate;
        try
          Grid.Items.Clear;
          for I := 0 to High(FLanes) do
          begin
            It := Grid.Items.Add;
            It.Caption := FLanes[I].Name;
            It.SubItems.Add(FLanes[I].Device);
            It.SubItems.Add(IntToStr(FLanes[I].Port));
            Txt := W.Health[I];
            if Txt = 'ready' then Txt := Tr('health_ready')
            else if Txt = 'loading' then Txt := Tr('health_loading')
            else Txt := Tr('health_down');
            It.SubItems.Add(Txt);
            It.SubItems.Add(FLanes[I].Model);
            It.SubItems.Add(IntToStr(FLanes[I].Context));
          end;
        finally
          Grid.Items.EndUpdate;
        end;
        EmptyLbl.Visible := Length(FLanes) = 0;
        UpdateLaneBoxes;
      end;
    wkScript:
      begin
        FScriptBusy := False;
        StartBtn.Enabled := True;
        StopBtn.Enabled := True;
        if W.Err <> '' then Log(Tr('error') + ': ' + W.Err)
        else
        begin
          Log(Trim(W.OutText));
          Log(Tr('finished') + ' ' + IntToStr(W.ExitCode));
        end;
        StartRefresh;
      end;
    wkChat:
      begin
        FChatBusy := False;
        ChatSendBtn.Enabled := True;
        { drop the "waiting" line }
        if ChatMemo.Lines.Count > 0 then ChatMemo.Lines.Delete(ChatMemo.Lines.Count - 1);
        if W.Err <> '' then
        begin
          ChatMemo.Lines.Add(Tr('error') + ': ' + W.Err);
          { take the unanswered question out of the history, the box keeps no text, so ask again }
          FChat.Delete(FChat.Count - 1);
        end
        else
        begin
          AddMessage(FChat, 'assistant', W.Reply);
          ChatMemo.Lines.Add(W.Reply);
        end;
        ChatMemo.Lines.Add('');
      end;
    wkDuo:
      begin
        FDuoBusy := False;
        DuoRunBtn.Enabled := True;
        if W.Err <> '' then DuoOut.Lines.Add(Tr('error') + ': ' + W.Err);
      end;
  end;
end;

end.
