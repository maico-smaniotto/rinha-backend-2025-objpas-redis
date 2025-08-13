unit Payments.Repository;

{$mode ObjFPC}{$H+}

interface

uses
  Classes,
  SysUtils,
  fpjson,
  jsonparser,
  DateUtils,
  Redis.Client,
  Payments.Data;

type
  TPaymentRepository = class
  private
    FRedisClient: TRedisClient;
    function DateTimeToISO8601(const DateTime: TDateTime): string;
    function DateTimeToScore(const DateTime: TDateTime): string;
  public
    constructor Create;
    destructor Destroy; override;

    procedure SavePayment(APayment: TPayment; ARequestedAt: TDateTime; AIsDefault: Boolean);
    function GetSummary(AStartDate, AEndDate: TDateTime): string;
  end;

implementation

uses
  StrUtils,
  Math;

constructor TPaymentRepository.Create;
begin
  inherited Create;
  {$ifopt D+}
  FRedisClient := TRedisClient.Create('localhost', 6379);
  {$else}
  FRedisClient := TRedisClient.Create('redis', 6379);
  {$endif}

  //FRedisClient := TRedisClient.Create('172.25.0.2', 6379);
end;

destructor TPaymentRepository.Destroy;
begin
  FRedisClient.Free;
  inherited Destroy;
end;

function TPaymentRepository.DateTimeToISO8601(const DateTime: TDateTime): string;
begin
  Result := FormatDateTime('yyyy-mm-dd"T"hh:nn:ss".000Z"', DateTime);
end;

function TPaymentRepository.DateTimeToScore(const DateTime: TDateTime): string;
begin
  Result := FloatToStr(DateTime);
end;

procedure TPaymentRepository.SavePayment(APayment: TPayment; ARequestedAt: TDateTime; AIsDefault: Boolean);
var
  Key: string;
  ProcessorType: string;
  ContentJson: string;
begin
  ProcessorType := IfThen(AIsDefault, 'default', 'fallback');
  Key := Format('payment:%s:%s', [ProcessorType, APayment.CorrelationId]);

  ContentJson := Format(
    '{"correlationId":"%s","amount":%.2f,"requestedAt":"%s","isDefault":%s}',
    [APayment.CorrelationId, APayment.Amount, DateTimeToISO8601(ARequestedAt), BoolToStr(AIsDefault, 'true', 'false')]
  );

  // Store payment data
  FRedisClient.SetValue(Key, ContentJson);

  // Add to sorted set for date range queries
  FRedisClient.ZAdd(
    Format('payments:%s:by_date', [ProcessorType]),
    DateTimeToScore(ARequestedAt),
    Key
  );
end;

function TPaymentRepository.GetSummary(AStartDate, AEndDate: TDateTime): string;
var
  DefaultKeys, FallbackKeys: TStringList;
  DefaultCount, FallbackCount, I: Integer;
  DefaultAmount, FallbackAmount, Amount: Double;
  Key, PaymentData: string;
  PaymentJson: TJSONObject;
begin
  DefaultCount := 0;
  FallbackCount := 0;
  DefaultAmount := 0.0;
  FallbackAmount := 0.0;

  // Get default payments in date range
  DefaultKeys := FRedisClient.ZRangeByScore(
    'payments:default:by_date',
    DateTimeToScore(AStartDate),
    DateTimeToScore(AEndDate)
  );

  try
    for i := 0 to DefaultKeys.Count - 1 do
    begin
      Key := DefaultKeys[i];
      PaymentData := FRedisClient.GetValue(Key);
      if PaymentData <> '' then
      begin
        PaymentJson := GetJSON(PaymentData) as TJSONObject;
        try
          Amount := PaymentJson.Get('amount', 0.0);
          DefaultAmount := DefaultAmount + RoundTo(Amount, -2);
          Inc(DefaultCount);
        finally
          PaymentJson.Free;
        end;
      end;
    end;
  finally
    DefaultKeys.Free;
  end;

  // Get fallback payments in date range
  FallbackKeys := FRedisClient.ZRangeByScore(
    'payments:fallback:by_date',
    DateTimeToScore(AStartDate),
    DateTimeToScore(AEndDate)
  );

  try
    for i := 0 to FallbackKeys.Count - 1 do
    begin
      Key := FallbackKeys[i];
      PaymentData := FRedisClient.GetValue(Key);
      if PaymentData <> '' then
      begin
        PaymentJson := GetJSON(PaymentData) as TJSONObject;
        try
          Amount := PaymentJson.Get('amount', 0.0);
          FallbackAmount := FallbackAmount + RoundTo(Amount, -2);
          Inc(FallbackCount);
        finally
          PaymentJson.Free;
        end;
      end;
    end;
  finally
    FallbackKeys.Free;
  end;

  {
      "default" : {
          "totalRequests": 43236,
          "totalAmount": 415542345.98
      },
      "fallback" : {
          "totalRequests": 423545,
          "totalAmount": 329347.34
      }
  }

  Result := Format(
    '{"default":{"totalRequests":%d,"totalAmount":%.2f},"fallback":{"totalRequests":%d,"totalAmount":%.2f}}',
    [DefaultCount, DefaultAmount, FallbackCount, FallbackAmount]
  );
end;

end.
