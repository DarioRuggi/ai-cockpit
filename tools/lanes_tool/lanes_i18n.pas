{ lanes_i18n - interface texts in English, Hebrew and Spanish.
  Tr('key') returns the text in the language set with SetLang. A missing
  translation falls back to English, a missing key to the key itself. }
unit lanes_i18n;

{$mode objfpc}{$H+}

interface

procedure SetLang(const L: string);
function CurrentLang: string;
function Tr(const Key: string): string;

implementation

uses
  Classes, SysUtils;

var
  Lang: string = 'en';
  En, He, Es: TStringList;

{ one line per text: key, English, Hebrew, Spanish }
procedure A(const K, E, H, S: string);
begin
  En.Values[K] := E;
  He.Values[K] := H;
  Es.Values[K] := S;
end;

procedure SetLang(const L: string);
begin
  if (L = 'he') or (L = 'es') then Lang := L else Lang := 'en';
end;

function CurrentLang: string;
begin
  Result := Lang;
end;

function Tr(const Key: string): string;
var
  L: TStringList;
begin
  if Lang = 'he' then L := He else if Lang = 'es' then L := Es else L := En;
  Result := L.Values[Key];
  if Result = '' then Result := En.Values[Key];
  if Result = '' then Result := Key;
end;

initialization
  En := TStringList.Create; He := TStringList.Create; Es := TStringList.Create;
  A('title', 'Lanes Tool', 'כלי נתיבי מודלים', 'Herramienta de carriles');
  A('tab_lanes', 'Lanes', 'נתיבים', 'Carriles');
  A('tab_chat', 'Chat', 'צ''אט', 'Chat');
  A('tab_duo', 'Two models', 'שני מודלים', 'Dos modelos');
  A('tab_settings', 'Settings', 'הגדרות', 'Ajustes');
  A('theme', 'Dark / Light', 'כהה / בהיר', 'Oscuro / Claro');
  A('language', 'Language', 'שפה', 'Idioma');
  A('preset', 'Preset', 'תבנית', 'Preset');
  A('start', 'Start', 'הפעלה', 'Iniciar');
  A('stop', 'Stop all', 'עצירת הכל', 'Detener todo');
  A('refresh', 'Refresh', 'רענון', 'Actualizar');
  A('col_name', 'Lane', 'נתיב', 'Carril');
  A('col_device', 'Device', 'התקן', 'Dispositivo');
  A('col_port', 'Port', 'פורט', 'Puerto');
  A('col_health', 'Status', 'מצב', 'Estado');
  A('col_model', 'Model', 'מודל', 'Modelo');
  A('col_ctx', 'Context', 'הקשר', 'Contexto');
  A('health_ready', '● ready', '● מוכן', '● listo');
  A('health_loading', '◐ loading', '◐ נטען', '◐ cargando');
  A('health_down', '○ down', '○ כבוי', '○ apagado');
  A('no_lanes', 'No lanes running. Pick a preset and press Start.', 'אין נתיבים פעילים. בחרו תבנית ולחצו על הפעלה.', 'No hay carriles activos. Elija un preset y pulse Iniciar.');
  A('lane', 'Lane', 'נתיב', 'Carril');
  A('nothink', 'Thinking off', 'ללא חשיבה', 'Sin razonamiento');
  A('send', 'Send', 'שליחה', 'Enviar');
  A('clear', 'Clear', 'ניקוי', 'Borrar');
  A('you', 'You', 'את/ה', 'Usted');
  A('waiting', 'waiting for the answer…', 'ממתין לתשובה…', 'esperando la respuesta…');
  A('lane_a', 'Lane A', 'נתיב א', 'Carril A');
  A('lane_b', 'Lane B', 'נתיב ב', 'Carril B');
  A('mode', 'Mode', 'מצב', 'Modo');
  A('mode_relay', 'relay: A answers, B post-processes', 'relay: א עונה, ב מעבד', 'relay: A responde, B procesa');
  A('mode_review', 'review: B reviews A, A rewrites', 'review: ב בודק את א, א כותב מחדש', 'review: B revisa a A, A reescribe');
  A('mode_chat', 'chat: A and B talk', 'chat: א וב משוחחים', 'chat: A y B conversan');
  A('rounds', 'Rounds', 'סבבים', 'Rondas');
  A('instruction', 'Instruction for B (relay)', 'הוראה ל-ב (relay)', 'Instrucción para B (relay)');
  A('instruction_default', 'Translate to Hebrew.', 'Translate to Hebrew.', 'Translate to Hebrew.');
  A('prompt', 'Question or topic', 'שאלה או נושא', 'Pregunta o tema');
  A('run', 'Run', 'הרצה', 'Ejecutar');
  A('pick_two', 'Pick two lanes first (start a preset on the Lanes tab).', 'בחרו שני נתיבים (הפעילו תבנית בלשונית נתיבים).', 'Elija dos carriles (inicie un preset en la pestaña Carriles).');
  A('set_script', 'Path of llm_lanes.sh', 'נתיב llm_lanes.sh', 'Ruta de llm_lanes.sh');
  A('set_models', 'Model folder', 'תיקיית מודלים', 'Carpeta de modelos');
  A('set_llama', 'llama-server (empty = from PATH)', 'llama-server (ריק = מתוך PATH)', 'llama-server (vacío = del PATH)');
  A('set_state', 'State folder', 'תיקיית מצב', 'Carpeta de estado');
  A('set_gport', 'First GPU port', 'פורט GPU ראשון', 'Primer puerto GPU');
  A('set_cport', 'First CPU port', 'פורט CPU ראשון', 'Primer puerto CPU');
  A('set_rocm', 'ROCm build (set HSA_OVERRIDE_GFX_VERSION=10.3.0)', 'גרסת ROCm (HSA_OVERRIDE_GFX_VERSION=10.3.0)', 'Compilación ROCm (HSA_OVERRIDE_GFX_VERSION=10.3.0)');
  A('save', 'Save', 'שמירה', 'Guardar');
  A('saved', 'Settings saved.', 'ההגדרות נשמרו.', 'Ajustes guardados.');
  A('script_missing', 'llm_lanes.sh was not found at the path in Settings.', 'llm_lanes.sh לא נמצא בנתיב שבהגדרות.', 'No se encontró llm_lanes.sh en la ruta de Ajustes.');
  A('starting', 'Starting preset', 'מפעיל תבנית', 'Iniciando preset');
  A('stopping', 'Stopping all lanes…', 'עוצר את כל הנתיבים…', 'Deteniendo todos los carriles…');
  A('finished', 'finished, exit code', 'הסתיים, קוד יציאה', 'terminado, código de salida');
  A('error', 'Error', 'שגיאה', 'Error');
  A('log', 'Log', 'יומן', 'Registro');
  A('busy', 'Still working on the previous request.', 'עדיין מטפל בבקשה הקודמת.', 'Aún se está procesando la solicitud anterior.');
finalization
  En.Free; He.Free; Es.Free;
end.
