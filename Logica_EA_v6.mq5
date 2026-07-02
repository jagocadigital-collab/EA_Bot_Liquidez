//+------------------------------------------------------------------+
//|                                              Logica_EA_v6.mq5     |
//|  EA de toma de liquidez M5 con filtro de tendencia H4/H1          |
//|  Basado en: logica_trading_EA_20260630.md (v2.0)                  |
//|  + Sistema de logging CSV portado de EA_Liquidez_con_Jaime_v4.mq5 |
//|    (14 columnas base + 17 columnas de contexto). NO incluye el    |
//|    simulador retroactivo de niveles 1:1-1:4 ni MFE/MAE/post-cierre|
//|    de v4 (fuera de alcance de esta fase, por decision explicita). |
//|                                                                    |
//|  SUPUESTOS A CONFIRMAR (Seccion 10 del doc base):                 |
//|  1) Offset del broker respecto a GMT/UTC fijo todo el ano (7h).   |
//|  2) "El nivel" de las columnas de contexto (BarridoLimpio,        |
//|     CierreVsNivel_ATR, TocasNivel, AntiguedadNivel_Horas) se      |
//|     redefine como el extremo de la vela M5 en shift 2 (high[2]    |
//|     alcista / low[2] bajista) -- el nivel que la vela de liquidez |
//|     efectivamente rompe con el cierre -- ya que el concepto de    |
//|     "nivel de liquidez H4" del v4 no existe en la logica          |
//|     corregida (H4 aqui solo filtra direccion, no fija un precio). |
//+------------------------------------------------------------------+
#property copyright "Logica EA"
#property version   "6.00"
#property strict

#include <Trade\Trade.mqh>

//=====================================================================
// INPUTS
//=====================================================================
input group "=== Gestion de ordenes ==="
input bool   InpUsarLotePorRiesgo  = false;  // false = lote fijo (InpLotSize) | true = % de riesgo
input double InpLotSize            = 0.10;   // Lote fijo (usado si InpUsarLotePorRiesgo = false)
input double InpRiskPercent        = 1.0;    // % del balance a arriesgar (usado si InpUsarLotePorRiesgo = true)
input ulong  InpMagicNumber        = 20260630;
input double InpMinSLPips          = 5.0;    // SL minimo permitido (pips). Si el SL natural es menor, se amplia hasta este valor
input double InpMaxSLPips          = 10.0;   // SL maximo permitido (pips)

input group "=== Horario (hora del servidor -> NY) ==="
input int    InpServerToGMTOffset  = 7;      // Offset servidor respecto a GMT/UTC (horas)
input bool   InpBrokerOffsetFijo   = true;   // true = el offset no cambia con DST de NY

input group "=== Simbolos operados ==="
input string InpSimbolo1           = "EURUSD";
input string InpSimbolo2           = "GBPUSD";

input group "=== Logging CSV (portado de EA_Liquidez_con_Jaime_v4) ==="
input bool   InpUsarLoggingCSV     = true;   // Guardar cada operacion ejecutada en un CSV (uno por instrumento)
input string InpSubcarpetaCSV      = "Logica_EA_v6_Data"; // Subcarpeta dentro de Terminal\Common\Files\
input string InpNombreSetup        = "H4H1_LiquidezM5";   // Columna Setup del CSV

//=====================================================================
// TIPOS
//=====================================================================
enum ENUM_TENDENCIA
  {
   TENDENCIA_INDEFINIDA = 0,
   TENDENCIA_ALCISTA    = 1,
   TENDENCIA_BAJISTA    = 2
  };

//--- 17 columnas de contexto (Lote 1, portadas de v4) -----------------
struct ContextoEntrada
  {
   double  distEMA50_ATR;
   double  distEMA200_ATR;
   double  mechaCuerpoV1;
   double  tamV1_ATR;
   double  tamV2_ATR;
   bool    barridoLimpio;
   double  cierreVsNivel_ATR;
   int     minDesdeAperturaSesion;
   bool    solapeLonNY;
   string  diaSemana;
   double  atrRel;
   string  claseActivo;
   string  estructuraH1;
   bool    entradaAFavorEstructura;
   int     tocasNivel;
   double  antiguedadNivelHoras;
   int     minANoticia;
  };

struct SymbolState
  {
   string          symbol;
   ENUM_TENDENCIA  direccionH4;
   ENUM_TENDENCIA  direccionH1;
   datetime        ultimaVelaH4;
   datetime        ultimaVelaH1;
   datetime        ultimaVelaM5;

   //--- handles de indicadores para las columnas de contexto
   int             hATR_H1;
   int             hATR_M5;
   int             hEMA50_H1;
   int             hEMA200_H1;
  };

//--- registro de una operacion abierta, pendiente de escribir su fila CSV al cerrar
struct RegistroCSV
  {
   string          symbol;
   ulong           ticket;
   bool            esCompra;
   datetime        horaEntrada;
   double          precioEntrada;
   double          slFinal;
   double          tpFinal;
   double          distanciaSLPips;
   double          lotaje;
   ContextoEntrada ctx;
  };

//=====================================================================
// GLOBALES
//=====================================================================
SymbolState  g_estados[2];
CTrade       g_trade;
RegistroCSV  g_registrosCSV[]; // operaciones abiertas en espera de cierre para escribir su fila CSV

//+------------------------------------------------------------------+
//| OnInit                                                            |
//+------------------------------------------------------------------+
int OnInit()
  {
   g_estados[0].symbol = InpSimbolo1;
   g_estados[1].symbol = InpSimbolo2;

   for(int i = 0; i < 2; i++)
     {
      g_estados[i].direccionH4  = TENDENCIA_INDEFINIDA;
      g_estados[i].direccionH1  = TENDENCIA_INDEFINIDA;
      g_estados[i].ultimaVelaH4 = 0;
      g_estados[i].ultimaVelaH1 = 0;
      g_estados[i].ultimaVelaM5 = 0;

      if(!SymbolSelect(g_estados[i].symbol, true))
        {
         Print("ERROR: no se pudo seleccionar el simbolo ", g_estados[i].symbol);
         return(INIT_FAILED);
        }

      //--- indicadores de contexto (Lote 1)
      g_estados[i].hATR_H1    = iATR(g_estados[i].symbol, PERIOD_H1, 14);
      g_estados[i].hATR_M5    = iATR(g_estados[i].symbol, PERIOD_M5, 14);
      g_estados[i].hEMA50_H1  = iMA (g_estados[i].symbol, PERIOD_H1, 50,  0, MODE_EMA, PRICE_CLOSE);
      g_estados[i].hEMA200_H1 = iMA (g_estados[i].symbol, PERIOD_H1, 200, 0, MODE_EMA, PRICE_CLOSE);

      if(g_estados[i].hATR_H1 == INVALID_HANDLE || g_estados[i].hATR_M5 == INVALID_HANDLE ||
         g_estados[i].hEMA50_H1 == INVALID_HANDLE || g_estados[i].hEMA200_H1 == INVALID_HANDLE)
         Print("[", g_estados[i].symbol, "] AVISO: no se pudo crear algun indicador de contexto. Esas columnas saldran en 0.");

      InicializarCSV(g_estados[i].symbol);
     }

   g_trade.SetExpertMagicNumber(InpMagicNumber);

   return(INIT_SUCCEEDED);
  }

//+------------------------------------------------------------------+
//| OnDeinit                                                          |
//+------------------------------------------------------------------+
void OnDeinit(const int reason)
  {
   for(int i = 0; i < 2; i++)
     {
      if(g_estados[i].hATR_H1    != INVALID_HANDLE) IndicatorRelease(g_estados[i].hATR_H1);
      if(g_estados[i].hATR_M5    != INVALID_HANDLE) IndicatorRelease(g_estados[i].hATR_M5);
      if(g_estados[i].hEMA50_H1  != INVALID_HANDLE) IndicatorRelease(g_estados[i].hEMA50_H1);
      if(g_estados[i].hEMA200_H1 != INVALID_HANDLE) IndicatorRelease(g_estados[i].hEMA200_H1);
     }
  }

//+------------------------------------------------------------------+
//| OnTick - punto de entrada principal                               |
//+------------------------------------------------------------------+
void OnTick()
  {
//--- Siempre: revisar si alguna operacion en registro ya cerro (para escribir su fila CSV)
   if(InpUsarLoggingCSV)
      RevisarCierresPendientesCSV();

   for(int i = 0; i < 2; i++)
      ProcesarSimbolo(g_estados[i]);
  }

//+------------------------------------------------------------------+
//| Procesa la logica completa para un simbolo                        |
//+------------------------------------------------------------------+
void ProcesarSimbolo(SymbolState &st)
  {
   ActualizarDireccionH4(st);
   ActualizarDireccionH1(st);

   if(!HayNuevaVela(st.symbol, PERIOD_M5, st.ultimaVelaM5))
      return;

// --- 1. Horario de operacion ---
   if(!DentroDeHorarioOperacion())
      return;

// --- 2. Posicion abierta ---
   if(ExistePosicionAbierta(st.symbol))
      return;

// --- 3. Tendencia general (H4 y H1 deben coincidir) ---
   ENUM_TENDENCIA direccion = TendenciaGeneralHabilitada(st);
   if(direccion == TENDENCIA_INDEFINIDA)
      return;

// --- 4. Señal de toma de liquidez en M5 ---
   if(!EvaluarGatilloM5(st.symbol, direccion))
      return;

// --- 5. Precio de entrada ---
   double precioEntrada = (direccion == TENDENCIA_ALCISTA)
                           ? SymbolInfoDouble(st.symbol, SYMBOL_ASK)
                           : SymbolInfoDouble(st.symbol, SYMBOL_BID);

// --- 6. SL: nivel + validacion de distancia maxima ---
   double slPrice = 0.0, distanciaSLPips = 0.0;
   if(!CalcularYValidarSL(st.symbol, direccion, precioEntrada, slPrice, distanciaSLPips))
      return;

// --- 7. TP: calculo 1:1 + validacion contra nivel mas cercano (M15/H1/H4) ---
   double distanciaSLPrecio = MathAbs(precioEntrada - slPrice);
   double tpPrice = 0.0;
   if(!CalcularYValidarTP(st.symbol, direccion, precioEntrada, distanciaSLPrecio, tpPrice))
      return;

// --- 8. Lotaje (fijo o por % de riesgo) ---
   double lotaje = CalcularLotaje(st.symbol, distanciaSLPips);
   if(lotaje <= 0.0)
     {
      Print("[", st.symbol, "] Señal descartada: lotaje calculado invalido.");
      return;
     }

// --- 9. Todos los filtros pasados: abrir orden ---
   AbrirOrden(st, direccion, precioEntrada, slPrice, tpPrice, distanciaSLPips, lotaje);
  }

//+------------------------------------------------------------------+
//| Detecta si hay una nueva vela en un simbolo/timeframe dado         |
//+------------------------------------------------------------------+
bool HayNuevaVela(const string symbol, ENUM_TIMEFRAMES tf, datetime &ultimaVelaGuardada)
  {
   datetime tiempoVelaActual = iTime(symbol, tf, 0);
   if(tiempoVelaActual == 0)
      return(false);

   if(tiempoVelaActual != ultimaVelaGuardada)
     {
      ultimaVelaGuardada = tiempoVelaActual;
      return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Seccion 3 y Fallo 1: dirección H4                                  |
//+------------------------------------------------------------------+
void ActualizarDireccionH4(SymbolState &st)
  {
   if(!HayNuevaVela(st.symbol, PERIOD_H4, st.ultimaVelaH4))
      return;

   double close1 = iClose(st.symbol, PERIOD_H4, 1);
   double open1  = iOpen(st.symbol, PERIOD_H4, 1);

   if(close1 > open1)
      st.direccionH4 = TENDENCIA_ALCISTA;
   else if(close1 < open1)
      st.direccionH4 = TENDENCIA_BAJISTA;
   else
      st.direccionH4 = TENDENCIA_INDEFINIDA;
  }

//+------------------------------------------------------------------+
//| Seccion 3 y Fallo 2: dirección H1 (una sola vela, sin confluencia) |
//+------------------------------------------------------------------+
void ActualizarDireccionH1(SymbolState &st)
  {
   if(!HayNuevaVela(st.symbol, PERIOD_H1, st.ultimaVelaH1))
      return;

   double close1 = iClose(st.symbol, PERIOD_H1, 1);
   double open1  = iOpen(st.symbol, PERIOD_H1, 1);

   if(close1 > open1)
      st.direccionH1 = TENDENCIA_ALCISTA;
   else if(close1 < open1)
      st.direccionH1 = TENDENCIA_BAJISTA;
   else
      st.direccionH1 = TENDENCIA_INDEFINIDA;
  }

//+------------------------------------------------------------------+
//| Seccion 4: H4 y H1 deben coincidir                                 |
//+------------------------------------------------------------------+
ENUM_TENDENCIA TendenciaGeneralHabilitada(const SymbolState &st)
  {
   if(st.direccionH4 == TENDENCIA_INDEFINIDA || st.direccionH1 == TENDENCIA_INDEFINIDA)
      return(TENDENCIA_INDEFINIDA);

   if(st.direccionH4 == TENDENCIA_ALCISTA && st.direccionH1 == TENDENCIA_ALCISTA)
      return(TENDENCIA_ALCISTA);

   if(st.direccionH4 == TENDENCIA_BAJISTA && st.direccionH1 == TENDENCIA_BAJISTA)
      return(TENDENCIA_BAJISTA);

   return(TENDENCIA_INDEFINIDA);
  }

//+------------------------------------------------------------------+
//| Determina si una fecha UTC cae en horario de verano de EE.UU.      |
//+------------------------------------------------------------------+
bool EsHorarioVeranoUS(datetime tiempoUTC)
  {
   MqlDateTime dt;
   TimeToStruct(tiempoUTC, dt);
   int anio = dt.year;

   MqlDateTime inicioDt;
   inicioDt.year = anio; inicioDt.mon = 3; inicioDt.day = 1;
   inicioDt.hour = 7; inicioDt.min = 0; inicioDt.sec = 0;
   datetime marzo1 = StructToTime(inicioDt);
   MqlDateTime marzo1Dt; TimeToStruct(marzo1, marzo1Dt);
   int diasHastaPrimerDomingo = (7 - marzo1Dt.day_of_week) % 7;
   inicioDt.day = 1 + diasHastaPrimerDomingo + 7;
   datetime inicioDST = StructToTime(inicioDt);

   MqlDateTime finDt;
   finDt.year = anio; finDt.mon = 11; finDt.day = 1;
   finDt.hour = 6; finDt.min = 0; finDt.sec = 0;
   datetime nov1 = StructToTime(finDt);
   MqlDateTime nov1Dt; TimeToStruct(nov1, nov1Dt);
   int diasHastaPrimerDomingoNov = (7 - nov1Dt.day_of_week) % 7;
   finDt.day = 1 + diasHastaPrimerDomingoNov;
   datetime finDST = StructToTime(finDt);

   return(tiempoUTC >= inicioDST && tiempoUTC < finDST);
  }

//+------------------------------------------------------------------+
//| Hora UTC actual, a partir del offset configurado del servidor      |
//+------------------------------------------------------------------+
datetime ObtenerHoraUTC()
  {
   return(TimeCurrent() - InpServerToGMTOffset * 3600);
  }

//+------------------------------------------------------------------+
//| Convierte la hora actual del servidor a hora de Nueva York         |
//+------------------------------------------------------------------+
datetime ObtenerHoraNY(bool &esVeranoNY)
  {
   datetime tiempoUTC = ObtenerHoraUTC();
   esVeranoNY = EsHorarioVeranoUS(tiempoUTC);
   int offsetNY = esVeranoNY ? -4 : -5;
   return(tiempoUTC + offsetNY * 3600);
  }

//+------------------------------------------------------------------+
//| Seccion 2: ventana de operacion (verano/invierno NY)               |
//+------------------------------------------------------------------+
bool DentroDeHorarioOperacion()
  {
   bool esVeranoNY;
   datetime horaNY = ObtenerHoraNY(esVeranoNY);

   MqlDateTime dt;
   TimeToStruct(horaNY, dt);
   int minutosDesdeMedianoche = dt.hour * 60 + dt.min;

   int inicioMin, finMin;
   if(esVeranoNY) { inicioMin = 8 * 60;  finMin = 12 * 60; }
   else           { inicioMin = 9 * 60;  finMin = 13 * 60; }

   return(minutosDesdeMedianoche >= inicioMin && minutosDesdeMedianoche < finMin);
  }

//+------------------------------------------------------------------+
//| Minutos transcurridos desde la apertura de la sesion NY (hoy)      |
//+------------------------------------------------------------------+
int MinutosDesdeAperturaSesionNY()
  {
   bool esVeranoNY;
   datetime horaNY = ObtenerHoraNY(esVeranoNY);
   MqlDateTime dt;
   TimeToStruct(horaNY, dt);
   int minutosDelDia = dt.hour * 60 + dt.min;
   int aperturaMin = esVeranoNY ? (8 * 60) : (9 * 60);
   return(MathMax(0, minutosDelDia - aperturaMin));
  }

//+------------------------------------------------------------------+
//| Seccion 8: hay posicion abierta de este EA en este simbolo?        |
//+------------------------------------------------------------------+
bool ExistePosicionAbierta(const string symbol)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0)
         continue;
      if(PositionGetString(POSITION_SYMBOL) == symbol &&
         PositionGetInteger(POSITION_MAGIC) == (long)InpMagicNumber)
         return(true);
     }
   return(false);
  }

//+------------------------------------------------------------------+
//| Seccion 5 y Fallo 3: señal de toma de liquidez en M5                |
//| shift 1 = vela de liquidez (recien cerrada); shift 2 = anterior     |
//+------------------------------------------------------------------+
bool EvaluarGatilloM5(const string symbol, ENUM_TENDENCIA direccion)
  {
   double high1 = iHigh(symbol, PERIOD_M5, 1);
   double low1  = iLow(symbol, PERIOD_M5, 1);
   double close1 = iClose(symbol, PERIOD_M5, 1);

   double high2 = iHigh(symbol, PERIOD_M5, 2);
   double low2  = iLow(symbol, PERIOD_M5, 2);

   if(direccion == TENDENCIA_ALCISTA)
      return((low1 < low2) && (close1 >= high2));
   else if(direccion == TENDENCIA_BAJISTA)
      return((high1 > high2) && (close1 <= low2));

   return(false);
  }

//+------------------------------------------------------------------+
//| Tamano de 1 pip para un simbolo (ajusta 3/5 digitos)                |
//+------------------------------------------------------------------+
double PipSize(const string symbol)
  {
   int digits = (int)SymbolInfoInteger(symbol, SYMBOL_DIGITS);
   double point = SymbolInfoDouble(symbol, SYMBOL_POINT);
   double factorPip = (digits == 3 || digits == 5) ? 10.0 : 1.0;
   return(point * factorPip);
  }

//+------------------------------------------------------------------+
//| Convierte una distancia de precio a pips                           |
//+------------------------------------------------------------------+
double ConvertirAPips(const string symbol, double distanciaPrecio)
  {
   double tamanoPip = PipSize(symbol);
   if(tamanoPip <= 0.0)
      return(0.0);
   return(distanciaPrecio / tamanoPip);
  }

//+------------------------------------------------------------------+
//| Seccion 6 y Fallo 4: SL = nivel de liquidez + piso de 5 pips /      |
//| limite de 10 pips. Si el SL natural es menor a InpMinSLPips, se     |
//| amplia el SL hasta ese piso (el precio de entrada no cambia).       |
//+------------------------------------------------------------------+
bool CalcularYValidarSL(const string symbol, ENUM_TENDENCIA direccion, double precioEntrada,
                         double &slPrice, double &distanciaSLPips)
  {
   double distanciaPrecio;

   if(direccion == TENDENCIA_ALCISTA)
     {
      slPrice = iLow(symbol, PERIOD_M5, 1);
      distanciaPrecio = precioEntrada - slPrice;
     }
   else
     {
      slPrice = iHigh(symbol, PERIOD_M5, 1);
      distanciaPrecio = slPrice - precioEntrada;
     }

   distanciaSLPips = ConvertirAPips(symbol, distanciaPrecio);

   if(distanciaSLPips <= 0.0)
      return(false);

   //--- Piso de SL: si el nivel de liquidez queda demasiado pegado al
   //    precio de entrada, alejamos el SL hasta el minimo configurado.
   if(distanciaSLPips < InpMinSLPips)
     {
      double distanciaMinPrecio = InpMinSLPips * PipSize(symbol);
      if(direccion == TENDENCIA_ALCISTA)
         slPrice = precioEntrada - distanciaMinPrecio;
      else
         slPrice = precioEntrada + distanciaMinPrecio;

      distanciaSLPips = InpMinSLPips;
     }

   if(distanciaSLPips > InpMaxSLPips)
      return(false);

   return(true);
  }

//+------------------------------------------------------------------+
//| Seccion 7: nivel mas cercano entre M15/H1/H4 (ultima vela cerrada)  |
//+------------------------------------------------------------------+
double ObtenerNivelMasCercano(const string symbol, ENUM_TENDENCIA direccion, double precioEntrada)
  {
   double niveles[3];

   if(direccion == TENDENCIA_ALCISTA)
     {
      niveles[0] = iHigh(symbol, PERIOD_M15, 1);
      niveles[1] = iHigh(symbol, PERIOD_H1, 1);
      niveles[2] = iHigh(symbol, PERIOD_H4, 1);
     }
   else
     {
      niveles[0] = iLow(symbol, PERIOD_M15, 1);
      niveles[1] = iLow(symbol, PERIOD_H1, 1);
      niveles[2] = iLow(symbol, PERIOD_H4, 1);
     }

   double nivelMasCercano = niveles[0];
   double distanciaMinima = MathAbs(precioEntrada - niveles[0]);

   for(int i = 1; i < 3; i++)
     {
      double distancia = MathAbs(precioEntrada - niveles[i]);
      if(distancia < distanciaMinima)
        {
         distanciaMinima = distancia;
         nivelMasCercano = niveles[i];
        }
     }

   return(nivelMasCercano);
  }

//+------------------------------------------------------------------+
//| Seccion 7 y Fallo 5: TP 1:1 + validacion contra nivel mas cercano   |
//+------------------------------------------------------------------+
bool CalcularYValidarTP(const string symbol, ENUM_TENDENCIA direccion, double precioEntrada,
                         double distanciaSLPrecio, double &tpPrice)
  {
   if(direccion == TENDENCIA_ALCISTA)
      tpPrice = precioEntrada + distanciaSLPrecio;
   else
      tpPrice = precioEntrada - distanciaSLPrecio;

   double nivelCercano = ObtenerNivelMasCercano(symbol, direccion, precioEntrada);

   bool valido;
   if(direccion == TENDENCIA_ALCISTA)
      valido = (tpPrice <= nivelCercano);
   else
      valido = (tpPrice >= nivelCercano);

   return(valido);
  }

//+------------------------------------------------------------------+
//| Lotaje: fijo (InpLotSize) o por % de riesgo (InpUsarLotePorRiesgo) |
//| Formula por riesgo portada de v4::CalcularLotaje()                 |
//+------------------------------------------------------------------+
double CalcularLotaje(const string symbol, double distanciaSLPips)
  {
   if(!InpUsarLotePorRiesgo)
      return(InpLotSize);

   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double montoRiesgo = balance * (InpRiskPercent / 100.0);

   double tickValue = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_VALUE);
   double tickSize  = SymbolInfoDouble(symbol, SYMBOL_TRADE_TICK_SIZE);
   double pipSize   = PipSize(symbol);

   double valorPorPip = (tickSize > 0) ? (tickValue / tickSize) * pipSize : 0.0;
   if(valorPorPip <= 0 || distanciaSLPips <= 0)
      return(0.0);

   double lotaje = montoRiesgo / (distanciaSLPips * valorPorPip);

   double lotStep = SymbolInfoDouble(symbol, SYMBOL_VOLUME_STEP);
   double lotMin  = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MIN);
   double lotMax  = SymbolInfoDouble(symbol, SYMBOL_VOLUME_MAX);

   if(lotStep <= 0)
      return(0.0);

   lotaje = MathFloor(lotaje / lotStep) * lotStep;
   lotaje = MathMax(lotMin, MathMin(lotMax, lotaje));

   return(lotaje);
  }

//+------------------------------------------------------------------+
//| Abre la orden de mercado y, si InpUsarLoggingCSV, registra el      |
//| contexto de entrada para escribir la fila CSV cuando cierre.       |
//+------------------------------------------------------------------+
void AbrirOrden(SymbolState &st, ENUM_TENDENCIA direccion, double precioEntrada,
                 double slPrice, double tpPrice, double distanciaSLPips, double lotaje)
  {
   int digits = (int)SymbolInfoInteger(st.symbol, SYMBOL_DIGITS);
   double slNormalizado = NormalizeDouble(slPrice, digits);
   double tpNormalizado = NormalizeDouble(tpPrice, digits);
   bool esCompra = (direccion == TENDENCIA_ALCISTA);

   bool resultado;
   if(esCompra)
      resultado = g_trade.Buy(lotaje, st.symbol, 0.0, slNormalizado, tpNormalizado, "LogicaEA liquidez alcista");
   else
      resultado = g_trade.Sell(lotaje, st.symbol, 0.0, slNormalizado, tpNormalizado, "LogicaEA liquidez bajista");

   if(!resultado)
     {
      Print("ERROR al abrir orden en ", st.symbol, ": ", g_trade.ResultRetcodeDescription());
      return;
     }

   ulong ticket = g_trade.ResultOrder();
   Print("[", st.symbol, "] ORDEN EJECUTADA. Ticket: ", ticket, " | ", esCompra ? "COMPRA" : "VENTA");

   if(InpUsarLoggingCSV)
     {
      double high1 = iHigh(st.symbol, PERIOD_M5, 1);
      double low1  = iLow(st.symbol, PERIOD_M5, 1);
      double open1 = iOpen(st.symbol, PERIOD_M5, 1);
      double close1 = iClose(st.symbol, PERIOD_M5, 1);
      double high2 = iHigh(st.symbol, PERIOD_M5, 2);
      double low2  = iLow(st.symbol, PERIOD_M5, 2);

      // "El nivel" = extremo de la vela M5 en shift 2 que el cierre de la vela
      // de liquidez rompio (ver supuesto documentado al inicio del archivo).
      double nivel = esCompra ? high2 : low2;

      ContextoEntrada ctx;
      CapturarContexto(ctx, st, esCompra, open1, close1, high1, low1, high2, low2,
                        nivel, precioEntrada);

      int n = ArraySize(g_registrosCSV);
      ArrayResize(g_registrosCSV, n + 1);
      g_registrosCSV[n].symbol          = st.symbol;
      g_registrosCSV[n].ticket          = ticket;
      g_registrosCSV[n].esCompra        = esCompra;
      g_registrosCSV[n].horaEntrada     = TimeCurrent();
      g_registrosCSV[n].precioEntrada   = precioEntrada;
      g_registrosCSV[n].slFinal         = slNormalizado;
      g_registrosCSV[n].tpFinal         = tpNormalizado;
      g_registrosCSV[n].distanciaSLPips = distanciaSLPips;
      g_registrosCSV[n].lotaje          = lotaje;
      g_registrosCSV[n].ctx             = ctx;
     }
  }

//=====================================================================
// COLUMNAS DE CONTEXTO (Lote 1 — portadas de EA_Liquidez_con_Jaime_v4)
//=====================================================================

//+------------------------------------------------------------------+
//| Lee el valor de un buffer de indicador en un shift dado.          |
//+------------------------------------------------------------------+
double LeerBuffer(int handle, int shift)
  {
   if(handle == INVALID_HANDLE)
      return(0.0);
   double buf[];
   if(CopyBuffer(handle, 0, shift, 1, buf) <= 0)
      return(0.0);
   return(buf[0]);
  }

//+------------------------------------------------------------------+
//| ATR relativo: ATR(14) actual / promedio de los ultimos 50.         |
//+------------------------------------------------------------------+
double CalcularATRRel(int handle)
  {
   if(handle == INVALID_HANDLE)
      return(0.0);
   double buf[];
   ArraySetAsSeries(buf, true);
   if(CopyBuffer(handle, 0, 1, 50, buf) < 50)
      return(0.0);
   double suma = 0.0;
   for(int i = 0; i < 50; i++)
      suma += buf[i];
   double prom = suma / 50.0;
   return((prom > 0) ? (buf[0] / prom) : 0.0);
  }

//+------------------------------------------------------------------+
//| ¿La moneda de 3 letras es una de las 8 mayores del Forex?         |
//+------------------------------------------------------------------+
bool EsMonedaMayor(string m)
  {
   string mayores[8] = {"USD","EUR","GBP","JPY","AUD","NZD","CAD","CHF"};
   for(int i = 0; i < 8; i++)
      if(m == mayores[i])
         return(true);
   return(false);
  }

//+------------------------------------------------------------------+
//| Clasifica el simbolo: mayor / cruce / indice / metal / energia.   |
//+------------------------------------------------------------------+
string ClaseDeActivo(const string symbol)
  {
   string s = symbol;
   StringToUpper(s);

   if(StringFind(s,"XAU")>=0 || StringFind(s,"XAG")>=0 || StringFind(s,"XPT")>=0 || StringFind(s,"XPD")>=0)
      return("metal");
   if(StringFind(s,"OIL")>=0 || StringFind(s,"WTI")>=0 || StringFind(s,"BRENT")>=0 || StringFind(s,"NGAS")>=0 ||
      StringFind(s,"XNG")>=0 || StringFind(s,"XBR")>=0 || StringFind(s,"XTI")>=0)
      return("energia");

   if(StringLen(s) >= 6)
     {
      string base  = StringSubstr(s, 0, 3);
      string quote = StringSubstr(s, 3, 3);
      if(EsMonedaMayor(base) && EsMonedaMayor(quote))
        {
         if(base == "USD" || quote == "USD")
            return("mayor");
         return("cruce");
        }
     }
   return("indice");
  }

//+------------------------------------------------------------------+
//| Nombre corto del dia de la semana de una hora dada.               |
//+------------------------------------------------------------------+
string NombreDiaSemana(datetime t)
  {
   MqlDateTime dt;
   TimeToStruct(t, dt);
   string dias[7] = {"Dom","Lun","Mar","Mie","Jue","Vie","Sab"};
   return(dias[dt.day_of_week]);
  }

//+------------------------------------------------------------------+
//| Estructura de mercado en H1 por fractales de 5 velas (BOS/CHoCH). |
//+------------------------------------------------------------------+
void CalcularEstructuraH1(const string symbol, bool esCompra, double precioEntrada,
                           string &estructura, bool &aFavor)
  {
   estructura = "INDEF";
   aFavor     = false;

   const int LOOKBACK = 60;
   double hi[], lo[];
   ArraySetAsSeries(hi, true);
   ArraySetAsSeries(lo, true);
   int nH = CopyHigh(symbol, PERIOD_H1, 1, LOOKBACK, hi);
   int nL = CopyLow (symbol, PERIOD_H1, 1, LOOKBACK, lo);
   int n = MathMin(nH, nL);
   if(n < 10)
      return;

   double sh[2]; int shCount = 0;
   double sl[2]; int slCount = 0;
   for(int k = 2; k <= n - 3 && (shCount < 2 || slCount < 2); k++)
     {
      bool esSwingHigh = (hi[k] > hi[k-1] && hi[k] > hi[k-2] && hi[k] > hi[k+1] && hi[k] > hi[k+2]);
      bool esSwingLow  = (lo[k] < lo[k-1] && lo[k] < lo[k-2] && lo[k] < lo[k+1] && lo[k] < lo[k+2]);
      if(esSwingHigh && shCount < 2) sh[shCount++] = hi[k];
      if(esSwingLow  && slCount < 2) sl[slCount++] = lo[k];
     }

   if(shCount < 2 || slCount < 2)
      return;

   bool HH = (sh[0] > sh[1]);
   bool HL = (sl[0] > sl[1]);
   bool LH = (sh[0] < sh[1]);
   bool LL = (sl[0] < sl[1]);

   int trend = 0;
   if(HH && HL) trend = +1;
   else if(LH && LL) trend = -1;

   bool rompioAlza = (precioEntrada > sh[0]);
   bool rompioBaja = (precioEntrada < sl[0]);

   if(rompioAlza)
      estructura = (trend == -1) ? "CHoCH_ALCISTA" : "BOS_ALCISTA";
   else if(rompioBaja)
      estructura = (trend == +1) ? "CHoCH_BAJISTA" : "BOS_BAJISTA";

   bool estrAlcista = (estructura == "BOS_ALCISTA" || estructura == "CHoCH_ALCISTA");
   bool estrBajista = (estructura == "BOS_BAJISTA" || estructura == "CHoCH_BAJISTA");
   aFavor = (esCompra && estrAlcista) || (!esCompra && estrBajista);
  }

//+------------------------------------------------------------------+
//| Cuenta cuantas de las ultimas 100 velas M5 tocaron el nivel        |
//| (±2 pips). "Tocar" = el nivel queda dentro del rango de la vela.  |
//+------------------------------------------------------------------+
int ContarToquesNivel(const string symbol, double nivel)
  {
   double tol = 2.0 * PipSize(symbol);
   MqlRates r[];
   ArraySetAsSeries(r, true);
   int c = CopyRates(symbol, PERIOD_M5, 1, 100, r);
   int cnt = 0;
   for(int i = 0; i < c; i++)
      if(r[i].low <= nivel + tol && r[i].high >= nivel - tol)
         cnt++;
   return(cnt);
  }

//+------------------------------------------------------------------+
//| Minutos hasta la noticia de alto impacto (USD/EUR/GBP) mas         |
//| cercana en el tiempo (antes o despues). 9999 si no hay.            |
//+------------------------------------------------------------------+
int MinutosANoticiaCercana()
  {
   datetime ahora = TimeTradeServer();
   datetime desde = ahora - 12*60*60;
   datetime hasta = ahora + 12*60*60;
   string monedas[3] = {"USD","EUR","GBP"};
   int mejor = 9999;

   for(int m = 0; m < 3; m++)
     {
      MqlCalendarValue valores[];
      int total = CalendarValueHistory(valores, desde, hasta, NULL, monedas[m]);
      if(total <= 0)
         continue;
      for(int i = 0; i < total; i++)
        {
         MqlCalendarEvent evento;
         if(!CalendarEventById(valores[i].event_id, evento))
            continue;
         if(evento.importance != CALENDAR_IMPORTANCE_HIGH)
            continue;
         int diff = (int)(MathAbs((double)(valores[i].time - ahora)) / 60.0);
         if(diff < mejor)
            mejor = diff;
        }
     }
   return(mejor);
  }

//+------------------------------------------------------------------+
//| CAPTURA TODO EL CONTEXTO de la entrada en el momento de la señal. |
//| V1 = vela de liquidez M5 (shift1); V2 = M5 anterior (shift2);      |
//| nivel = extremo de V2 roto por el cierre de V1 (ver supuesto).     |
//+------------------------------------------------------------------+
void CapturarContexto(ContextoEntrada &c, const SymbolState &st, bool esCompra,
                       double open_V1, double close_V1, double high_V1, double low_V1,
                       double high_V2, double low_V2,
                       double nivel, double precioEntrada)
  {
   double atrH1 = LeerBuffer(st.hATR_H1, 1);
   double atrM5 = LeerBuffer(st.hATR_M5, 1);

   double ema50  = LeerBuffer(st.hEMA50_H1, 1);
   double ema200 = LeerBuffer(st.hEMA200_H1, 1);
   c.distEMA50_ATR  = (atrH1 > 0 && ema50  > 0) ? (precioEntrada - ema50)  / atrH1 : 0.0;
   c.distEMA200_ATR = (atrH1 > 0 && ema200 > 0) ? (precioEntrada - ema200) / atrH1 : 0.0;

   double cuerpo = MathAbs(close_V1 - open_V1);
   double mecha  = esCompra ? (MathMin(open_V1, close_V1) - low_V1)
                            : (high_V1 - MathMax(open_V1, close_V1));
   c.mechaCuerpoV1 = (cuerpo > 0) ? (mecha / cuerpo) : 0.0;

   c.tamV1_ATR = (atrM5 > 0) ? ((high_V1 - low_V1) / atrM5) : 0.0;
   c.tamV2_ATR = (atrM5 > 0) ? ((high_V2 - low_V2) / atrM5) : 0.0;

   if(esCompra)
     {
      c.barridoLimpio     = (close_V1 > nivel);
      c.cierreVsNivel_ATR = (atrM5 > 0) ? ((close_V1 - nivel) / atrM5) : 0.0;
     }
   else
     {
      c.barridoLimpio     = (close_V1 < nivel);
      c.cierreVsNivel_ATR = (atrM5 > 0) ? ((nivel - close_V1) / atrM5) : 0.0;
     }

   datetime horaUTC = ObtenerHoraUTC();
   MqlDateTime g;
   TimeToStruct(horaUTC, g);
   int minGMT = g.hour * 60 + g.min;

   c.minDesdeAperturaSesion = MinutosDesdeAperturaSesionNY();
   c.solapeLonNY = (minGMT >= 13*60+30 && minGMT <= 17*60);
   c.diaSemana   = NombreDiaSemana(horaUTC);

   c.atrRel = CalcularATRRel(st.hATR_H1);
   c.claseActivo = ClaseDeActivo(st.symbol);

   CalcularEstructuraH1(st.symbol, esCompra, precioEntrada, c.estructuraH1, c.entradaAFavorEstructura);

   c.tocasNivel = ContarToquesNivel(st.symbol, nivel);

   // Antiguedad del nivel = horas desde el cierre de la vela M5 en shift 2
   // (ver supuesto documentado al inicio del archivo).
   datetime tiempoVela2 = iTime(st.symbol, PERIOD_M5, 2);
   if(tiempoVela2 > 0)
     {
      datetime cierreVela2 = tiempoVela2 + 5*60;
      double horas = (double)(TimeCurrent() - cierreVela2) / 3600.0;
      c.antiguedadNivelHoras = MathMax(0.0, horas);
     }
   else
      c.antiguedadNivelHoras = 0.0;

   c.minANoticia = MinutosANoticiaCercana();
  }

//=====================================================================
// LOGGING CSV (portado de EA_Liquidez_con_Jaime_v4, sin simulador
// de niveles 1:1-1:4 ni MFE/MAE/post-cierre)
//=====================================================================

//+------------------------------------------------------------------+
//| Nombre (con subcarpeta) del archivo CSV de un simbolo              |
//+------------------------------------------------------------------+
string NombreArchivoCSV(const string symbol)
  {
   if(InpSubcarpetaCSV == "")
      return(symbol + "_log.csv");
   return(InpSubcarpetaCSV + "\\" + symbol + "_log.csv");
  }

//+------------------------------------------------------------------+
//| Crea el archivo CSV con el encabezado si todavia no existe.        |
//+------------------------------------------------------------------+
void InicializarCSV(const string symbol)
  {
   if(!InpUsarLoggingCSV)
      return;

   string nombre = NombreArchivoCSV(symbol);
   if(FileIsExist(nombre, FILE_COMMON))
      return;

   int handle = FileOpen(nombre, FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ";");
   if(handle == INVALID_HANDLE)
     {
      Print("[", symbol, "] ERROR: no se pudo crear el archivo CSV ", nombre, ". Codigo: ", GetLastError());
      return;
     }

   FileWrite(handle,
      "FechaHora", "Instrumento", "Sesion", "Setup", "Tipo", "Ejecutado",
      "PrecioEntrada", "StopLoss", "TakeProfit", "DistanciaSLPips", "RatioReal",
      "Lotaje", "Resultado", "R_Obtenido",
      // --- Columnas de contexto (Lote 1) ---
      "DistEMA50_ATR", "DistEMA200_ATR", "Mecha_Cuerpo_V1",
      "TamV1_ATR", "TamV2_ATR", "BarridoLimpio", "CierreVsNivel_ATR",
      "MinDesdeAperturaSesion", "SolapeLonNY", "DiaSemana", "ATR_Rel",
      "ClaseActivo", "EstructuraH1", "EntradaAFavorEstructura",
      "TocasNivel", "AntiguedadNivel_Horas", "MinANoticia"
   );
   FileClose(handle);

   Print("[", symbol, "] Archivo CSV inicializado: ", nombre);
  }

//+------------------------------------------------------------------+
//| Revisa todos los registros pendientes; si su posicion ya cerro,    |
//| determina el resultado real y escribe la fila CSV.                 |
//+------------------------------------------------------------------+
void RevisarCierresPendientesCSV()
  {
   int n = ArraySize(g_registrosCSV);
   for(int i = n - 1; i >= 0; i--)
     {
      ulong ticket = g_registrosCSV[i].ticket;

      if(PositionSelectByTicket(ticket))
         continue; // sigue abierta

      bool fueGanadora = false;
      if(HistorySelectByPosition(ticket))
        {
         double profitTotal = 0.0;
         int totalDeals = HistoryDealsTotal();
         for(int d = 0; d < totalDeals; d++)
           {
            ulong dealTicket = HistoryDealGetTicket(d);
            profitTotal += HistoryDealGetDouble(dealTicket, DEAL_PROFIT)
                         + HistoryDealGetDouble(dealTicket, DEAL_SWAP)
                         + HistoryDealGetDouble(dealTicket, DEAL_COMMISSION);
           }
         fueGanadora = (profitTotal > 0);
        }
      else
        {
         Print("[", g_registrosCSV[i].symbol, "] Aviso: no se pudo leer el resultado del ticket ",
               ticket, ". Se omite del CSV.");
         EliminarRegistroCSV(i);
         continue;
        }

      EscribirFilaCSV(g_registrosCSV[i], fueGanadora);
      EliminarRegistroCSV(i);
     }
  }

//+------------------------------------------------------------------+
//| Elimina un registro del array (swap con el ultimo + resize)        |
//+------------------------------------------------------------------+
void EliminarRegistroCSV(int idx)
  {
   int ultimo = ArraySize(g_registrosCSV) - 1;
   if(idx != ultimo)
      g_registrosCSV[idx] = g_registrosCSV[ultimo];
   ArrayResize(g_registrosCSV, ultimo);
  }

//+------------------------------------------------------------------+
//| Escribe la fila final en el CSV de una operacion ya cerrada.       |
//| RatioReal = 1.0 siempre (TP:SL fijo 1:1 por la Seccion 7 del doc). |
//+------------------------------------------------------------------+
void EscribirFilaCSV(const RegistroCSV &m, bool fueGanadora)
  {
   if(!InpUsarLoggingCSV)
      return;

   string nombre = NombreArchivoCSV(m.symbol);
   int handle = FileOpen(nombre, FILE_READ | FILE_WRITE | FILE_CSV | FILE_ANSI | FILE_COMMON, ";");
   if(handle == INVALID_HANDLE)
     {
      Print("[", m.symbol, "] ERROR al abrir CSV para escribir fila. Codigo: ", GetLastError());
      return;
     }
   FileSeek(handle, 0, SEEK_END);

   int digitsSymbol = (int)SymbolInfoInteger(m.symbol, SYMBOL_DIGITS);
   string resultadoTexto = fueGanadora ? "GANADA" : "PERDIDA";
   string rObtenido = DoubleToString(fueGanadora ? 1.0 : -1.0, 2); // TP=SL 1:1 -> +1R / -1R

   FileWrite(handle,
      TimeToString(m.horaEntrada, TIME_DATE|TIME_SECONDS),
      m.symbol,
      "Nueva York", // unica sesion operada por esta version de la logica
      InpNombreSetup,
      m.esCompra ? "COMPRA" : "VENTA",
      "SI",
      DoubleToString(m.precioEntrada, digitsSymbol),
      DoubleToString(m.slFinal, digitsSymbol),
      DoubleToString(m.tpFinal, digitsSymbol),
      DoubleToString(m.distanciaSLPips, 1),
      DoubleToString(1.0, 2),
      DoubleToString(m.lotaje, 2),
      resultadoTexto,
      rObtenido,
      // --- Columnas de contexto (Lote 1) ---
      DoubleToString(m.ctx.distEMA50_ATR, 2),
      DoubleToString(m.ctx.distEMA200_ATR, 2),
      DoubleToString(m.ctx.mechaCuerpoV1, 2),
      DoubleToString(m.ctx.tamV1_ATR, 2),
      DoubleToString(m.ctx.tamV2_ATR, 2),
      m.ctx.barridoLimpio ? "SI" : "NO",
      DoubleToString(m.ctx.cierreVsNivel_ATR, 2),
      IntegerToString(m.ctx.minDesdeAperturaSesion),
      m.ctx.solapeLonNY ? "SI" : "NO",
      m.ctx.diaSemana,
      DoubleToString(m.ctx.atrRel, 2),
      m.ctx.claseActivo,
      m.ctx.estructuraH1,
      m.ctx.entradaAFavorEstructura ? "SI" : "NO",
      IntegerToString(m.ctx.tocasNivel),
      DoubleToString(m.ctx.antiguedadNivelHoras, 1),
      IntegerToString(m.ctx.minANoticia)
   );

   FileClose(handle);

   Print("[", m.symbol, "] Fila escrita en CSV — Ticket: ", m.ticket,
         " | Resultado: ", resultadoTexto, " | R: ", rObtenido);
  }
//+------------------------------------------------------------------+
