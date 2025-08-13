unit Redis.Client;

{$mode ObjFPC}{$H+}

interface

uses
  Classes,
  SysUtils,
  Sockets,
  BaseUnix,
  Process;

type
  ERedisException = class(Exception);

  { TRedisClient }

  TRedisClient = class
  private
    FHost: string;
    FPort: Integer;
    FSocket: TSocket;
    function FormatRedisCommand(const Args: array of string): string;
    function ReadResponse: string;
    procedure EnsureConnected;
    function ResolveHostname(const Hostname: string): string;
    function ParseBulkString(const Response: string; var StartPos: Integer): string;
  public
    constructor Create(const Host: string; Port: Integer);
    destructor Destroy; override;

    procedure Connect;
    procedure Disconnect;
    function ExecuteCommand(const Command: string): string;
    function SetValue(const Key, Value: string): Boolean;
    function GetValue(const Key: string): string;
    function ZAdd(const Key, Score, Member: string): Boolean;
    function ZRangeByScore(const Key, MinScore, MaxScore: string): TStringList;
  end;

implementation

function TRedisClient.ParseBulkString(const Response: string; var StartPos: Integer): string;
var
  LengthStr: string;
  Length: Integer;
  EndPos: Integer;
begin
  Result := '';

  // Encontra o fim da linha com o comprimento
  EndPos := StartPos;
  while (EndPos <= System.Length(Response)) and (Response[EndPos] <> #13) do
    Inc(EndPos);

  if EndPos > System.Length(Response) then
    Exit;

  // Extrai o comprimento
  LengthStr := Copy(Response, StartPos + 1, EndPos - StartPos - 1); // +1 para pular o '$'
  Length := StrToIntDef(LengthStr, -1);

  if Length = -1 then
  begin
    StartPos := EndPos + 2; // Pula #13#10
    Exit; // Valor null
  end;

  // Pula #13#10 após o comprimento
  StartPos := EndPos + 2;

  // Extrai o valor
  if StartPos + Length <= System.Length(Response) then
  begin
    Result := Copy(Response, StartPos, Length);
    StartPos := StartPos + Length + 2; // Pula o valor e #13#10
  end;
end;

function TRedisClient.ResolveHostname(const Hostname: string): string;
var
  Process: TProcess;
  Output: TStringList;
begin
  Result := Hostname; // Default fallback

  if (Pos('.', Hostname) > 0) and (Hostname[1] in ['0'..'9']) then
    Exit; // Já é um IP

  Process := TProcess.Create(nil);
  Output := TStringList.Create;
  try
    Process.Executable := '/usr/bin/getent';
    Process.Parameters.Add('hosts');
    Process.Parameters.Add(Hostname);
    Process.Options := [poWaitOnExit, poUsePipes];
    Process.Execute;

    Output.LoadFromStream(Process.Output);
    if (Output.Count > 0) and (Length(Output[0]) > 0) then
    begin
      // getent retorna: "IP hostname"
      Result := Copy(Output[0], 1, Pos(' ', Output[0]) - 1);
    end;
  finally
    Output.Free;
    Process.Free;
  end;
end;

constructor TRedisClient.Create(const Host: string; Port: Integer);
begin
  inherited Create;
  FHost := Host;
  FPort := Port;
  FSocket := -1;
end;

destructor TRedisClient.Destroy;
begin
  Disconnect;
  inherited Destroy;
end;

procedure TRedisClient.EnsureConnected;
begin
  if FSocket < 0 then
    Connect;
end;

procedure TRedisClient.Connect;
var
  Addr: TInetSockAddr;
  TimeVal: TTimeVal;
  ResolvedIP: string;
begin
  if FSocket >= 0 then
    Exit;

  FSocket := fpSocket(AF_INET, SOCK_STREAM, 0);
  if FSocket < 0 then
    raise ERedisException.Create('Erro ao criar socket');

  // Configura timeout de 3 segundos para conexão e leitura
  TimeVal.tv_sec := 3;
  TimeVal.tv_usec := 0;
  fpsetsockopt(FSocket, SOL_SOCKET, SO_RCVTIMEO, @TimeVal, SizeOf(TimeVal));
  fpsetsockopt(FSocket, SOL_SOCKET, SO_SNDTIMEO, @TimeVal, SizeOf(TimeVal));

  FillChar(Addr, SizeOf(Addr), 0);
  Addr.sin_family := AF_INET;
  Addr.sin_port := htons(FPort);

  // Resolve hostname usando getent para Docker
  ResolvedIP := ResolveHostname(FHost);
  Addr.sin_addr := StrToNetAddr(ResolvedIP);

  if fpConnect(FSocket, @Addr, SizeOf(Addr)) <> 0 then
  begin
    fpClose(FSocket);
    FSocket := -1;
    raise ERedisException.CreateFmt('Erro ao conectar em %s:%d', [FHost, FPort]);
  end;
end;

procedure TRedisClient.Disconnect;
begin
  if FSocket >= 0 then
  begin
    fpClose(FSocket);
    FSocket := -1;
  end;
end;

function TRedisClient.FormatRedisCommand(const Args: array of string): string;
var
  i: Integer;
begin
  Result := '*' + IntToStr(Length(Args)) + #13#10;
  for i := Low(Args) to High(Args) do
  begin
    Result := Result + '$' + IntToStr(Length(Args[i])) + #13#10;
    Result := Result + Args[i] + #13#10;
  end;
end;

function TRedisClient.ReadResponse: string;
var
  Buffer: array[0..4095] of Byte;
  BytesRead, TotalBytes: Integer;
  TempBuffer: string;
begin
  Result := '';
  TotalBytes := 0;

  repeat
    BytesRead := fpRecv(FSocket, @Buffer, SizeOf(Buffer), 0);
    if BytesRead > 0 then
    begin
      SetString(TempBuffer, PChar(@Buffer[0]), BytesRead);
      Result := Result + TempBuffer;
      TotalBytes := TotalBytes + BytesRead;
    end;
  until (BytesRead <= 0) or (BytesRead < SizeOf(Buffer));

  if TotalBytes = 0 then
    raise ERedisException.Create('Nenhum dado recebido do Redis');
end;

function TRedisClient.ExecuteCommand(const Command: string): string;
begin
  EnsureConnected;
  if fpSend(FSocket, PChar(Command), Length(Command), 0) <> Length(Command) then
    raise ERedisException.Create('Erro ao enviar comando');
  Result := ReadResponse;
end;

function TRedisClient.SetValue(const Key, Value: string): Boolean;
begin
  Result := Pos('+OK', ExecuteCommand(FormatRedisCommand(['SET', Key, Value]))) = 1;
end;

function TRedisClient.GetValue(const Key: string): string;
var
  Resp: string;
  StartPos: Integer;
begin
  Resp := ExecuteCommand(FormatRedisCommand(['GET', Key]));

  if (Length(Resp) > 0) and (Resp[1] = '$') then
  begin
    StartPos := 1;
    Result := ParseBulkString(Resp, StartPos);
  end
  else
    Result := '';
end;

function TRedisClient.ZAdd(const Key, Score, Member: string): Boolean;
var
  Resp: string;
begin
  Resp := ExecuteCommand(FormatRedisCommand(['ZADD', Key, Score, Member]));
  Result := (Length(Resp) > 0) and (Resp[1] = ':'); // número de elementos adicionados
end;

function TRedisClient.ZRangeByScore(const Key, MinScore, MaxScore: string): TStringList;
var
  Resp: string;
  StartPos: Integer;
  ArraySize: Integer;
  i: Integer;
  Value: string;
  LengthStr: string;
  EndPos: Integer;
begin
  Result := TStringList.Create;

  try
    Resp := ExecuteCommand(FormatRedisCommand(['ZRANGEBYSCORE', Key, MinScore, MaxScore]));

    if (Length(Resp) > 0) and (Resp[1] = '*') then
    begin
      // Encontra o fim da primeira linha para obter o tamanho do array
      EndPos := 2;
      while (EndPos <= Length(Resp)) and (Resp[EndPos] <> #13) do
        Inc(EndPos);

      LengthStr := Copy(Resp, 2, EndPos - 2);
      ArraySize := StrToIntDef(LengthStr, 0);

      StartPos := EndPos + 2; // Pula #13#10

      for i := 0 to ArraySize - 1 do
      begin
        Value := ParseBulkString(Resp, StartPos);
        if Value <> '' then
          Result.Add(Value);
      end;
    end;
  except
    Result.Free;
    raise;
  end;
end;

end.
