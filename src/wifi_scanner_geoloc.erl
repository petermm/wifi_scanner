%%%-------------------------------------------------------------------
%%% @doc Apple WiFi geolocation client using aprotobuf + ARPC wrapper.
%%%
%%% Wraps protobuf payload in Apple's ARPC (Apple Remote Procedure Call)
%%% binary frame and sends to gs-loc.apple.com/clls/wloc.
%%%
%%% Protobuf schema from CoreLocationProtobuf.framework:
%%%
%%%   AppleWLoc {
%%%     repeated WifiDevice wifi_devices = 2;
%%%     sint32 num_cell_results = 3;     // 0 = no cells
%%%     sint32 num_wifi_results = 4;     // -1 = all nearby
%%%     string app_bundle_id = 5;
%%%     CellTower cell_tower_request = 25;
%%%     DeviceType device_type = 33;
%%%   }
%%%
%%%   WifiDevice { string bssid = 1; }
%%%
%%%   Location { int64 latitude = 1; int64 longitude = 2; ... }
%%%   (lat/lng are int64 scaled by 1e-8)
%%%
%%% Reference: https://github.com/acheong08/apple-corelocation-experiments
%%% @end
%%%-------------------------------------------------------------------
-module(wifi_scanner_geoloc).

-export([geolocate/1]).

-define(WIFI_DEVICE_SCHEMA, #{
    bssid => {1, string}
}).

-define(APPLE_WLOC_REQUEST_SCHEMA, #{
    wifi_devices => {2, {repeated, {ref, 'WifiDevice'}}},
    num_cell_results => {3, sint32},
    num_wifi_results => {4, sint32}
}).

-define(LOCATION_SCHEMA, #{
    latitude => {1, int64},
    longitude => {2, int64},
    horizontal_accuracy => {3, int64}
}).

-define(APPLE_WLOC_RESPONSE_SCHEMA, #{
    wifi_devices => {2, {repeated, {ref, 'WifiDeviceResp'}}}
}).

-define(WIFI_DEVICE_RESP_SCHEMA, #{
    bssid => {1, string},
    location => {2, {ref, 'Location'}}
}).

-define(REGISTRY, #{
    'AppleWLocReq' => ?APPLE_WLOC_REQUEST_SCHEMA,
    'AppleWLocResp' => ?APPLE_WLOC_RESPONSE_SCHEMA,
    'WifiDevice' => ?WIFI_DEVICE_SCHEMA,
    'WifiDeviceResp' => ?WIFI_DEVICE_RESP_SCHEMA,
    'Location' => ?LOCATION_SCHEMA
}).

-define(ARPC_VERSION, 1).
-define(ARPC_LOCALE, <<"en-001_001">>).
-define(ARPC_APP_ID, <<"com.apple.locationd">>).
-define(ARPC_OS_VERSION, <<"18.6.2.22G100">>).
-define(ARPC_FUNCTION_ID, 1).

%% @doc Geocode a list of AP scan result maps.
%% Returns `{ok, #{lat => float(), lng => float(), accuracy => float()}}`
%% or `{error, Reason}`.
-spec geolocate([map()]) -> {ok, map()} | {error, term()}.
geolocate(APs) when is_list(APs) ->
    Filtered = [AP || AP <- APs, is_map(AP)],
    case Filtered of
        [] ->
            {error, no_access_points};
        _ ->
            case encode_request(Filtered) of
                {ok, Body} ->
                    io:format("wifi_scanner_geoloc: sending ~p bytes~n",
                              [byte_size(Body)]),
                    case send_request(Body) of
                        {ok, ResponseBody} ->
                            io:format("wifi_scanner_geoloc: received ~p bytes~n",
                                      [byte_size(ResponseBody)]),
                            decode_response(ResponseBody);
                        {error, Reason} ->
                            io:format("wifi_scanner_geoloc: request failed: ~p~n",
                                      [Reason]),
                            {error, {request_failed, Reason}}
                    end;
                {error, Reason} ->
                    io:format("wifi_scanner_geoloc: encode failed: ~p~n", [Reason]),
                    {error, {encode_failed, Reason}}
            end
    end.

encode_request(APs) ->
    try
        Devices = [#{bssid => format_bssid(maps:get(bssid, AP, <<>>))} || AP <- APs],
        RequestMap = #{
            wifi_devices => Devices,
            num_cell_results => 0,
            num_wifi_results => -1
        },
        ProtobufBody = iolist_to_binary(
            aprotobuf_encoder:encode(RequestMap, 'AppleWLocReq', ?REGISTRY)
        ),
        ArpcBody = build_arpc_request(ProtobufBody),
        {ok, ArpcBody}
    catch
        Class:Reason ->
            io:format("wifi_scanner_geoloc: encode error: ~p:~p~n", [Class, Reason]),
            {error, {Class, Reason}}
    end.

build_arpc_request(Payload) ->
    PLen = byte_size(Payload),
    <<?ARPC_VERSION:16/big-unsigned-integer,
      (byte_size(?ARPC_LOCALE)):16/big-unsigned-integer,
      ?ARPC_LOCALE/binary,
      (byte_size(?ARPC_APP_ID)):16/big-unsigned-integer,
      ?ARPC_APP_ID/binary,
      (byte_size(?ARPC_OS_VERSION)):16/big-unsigned-integer,
      ?ARPC_OS_VERSION/binary,
      ?ARPC_FUNCTION_ID:32/big-unsigned-integer,
      PLen:32/big-unsigned-integer,
      Payload/binary>>.

decode_response(Data) ->
    try
        DecRegistry = dec_registry(),
        case extract_arpc_payload(Data) of
            {ok, ProtobufBody} ->
                case aprotobuf_decoder:parse(ProtobufBody, 'AppleWLocResp', DecRegistry) of
                    #{wifi_devices := Devices} when is_list(Devices) ->
                        case extract_location(Devices) of
                            {ok, Lat, Lng, Acc} ->
                                {ok, #{lat => Lat, lng => Lng, accuracy => Acc}};
                            {error, _} = E ->
                                E
                        end;
                    Other ->
                        io:format("wifi_scanner_geoloc: unexpected response: ~p~n", [Other]),
                        {error, {unexpected_response, Other}}
                end;
            {error, Reason} ->
                io:format("wifi_scanner_geoloc: arpc parse failed: ~p~n", [Reason]),
                {error, {arpc_parse_failed, Reason}}
        end
    catch
        Class:Err ->
            io:format("wifi_scanner_geoloc: decode error: ~p:~p~n", [Class, Err]),
            {error, {Class, Err}}
    end.

extract_location(Devices) ->
    extract_location(Devices, undefined).

extract_location([], undefined) ->
    {error, no_location};
extract_location([], {Lat, Lng, Acc}) ->
    io:format("wifi_scanner_geoloc: location ~.9f,~.9f (+/-~.0fm)~n"
              "  https://www.openstreetmap.org/?mlat=~.9f&mlon=~.9f~n",
              [Lat, Lng, Acc, Lat, Lng]),
    {ok, Lat, Lng, Acc};
extract_location([Device | Rest], _Best) ->
        case Device of
        #{bssid := _BSSID, location := #{latitude := LatInt, longitude := LngInt,
                                         horizontal_accuracy := AccInt}} ->
            Lat = LatInt / 100000000.0,
            Lng = LngInt / 100000000.0,
            Acc = AccInt * 1.0,
            extract_location(Rest, {Lat, Lng, Acc});
        _ ->
            extract_location(Rest, undefined)
    end.

extract_arpc_payload(Data) ->
    DataSize = byte_size(Data),
    if
        DataSize < 10 ->
            {error, too_short};
        true ->
            <<_:10/binary, Payload/binary>> = Data,
            {ok, Payload}
    end.

send_request(Body) ->
    Host = "gs-loc.apple.com",
    Port = 443,
    try
        ok = ensure_ssl_started(),
        case ssl:connect(Host, Port, [{verify, verify_none}, {active, false}, {binary, true}]) of
            {ok, Sock} ->
                Request = build_http_request(Host, Body),
                case ssl:send(Sock, Request) of
                    ok ->
                        Result = receive_response(Sock, <<>>),
                        ssl:close(Sock),
                        Result;
                    {error, Reason} ->
                        ssl:close(Sock),
                        {error, {send_failed, Reason}}
                end;
            {error, Reason} ->
                {error, {connect_failed, Reason}}
        end
    catch
        Class:Err ->
            io:format("wifi_scanner_geoloc: ssl error: ~p:~p~n", [Class, Err]),
            {error, {Class, Err}}
    end.

ensure_ssl_started() ->
    try ssl:start()
    catch _:_ -> ok
    end.

build_http_request(Host, Body) ->
    iolist_to_binary([
        "POST /clls/wloc HTTP/1.1\r\n",
        "Host: ", Host, "\r\n",
        "Content-Type: application/x-www-form-urlencoded\r\n",
        "Content-Length: ", integer_to_list(byte_size(Body)), "\r\n",
        "User-Agent: locationd/2890.16.16 CFNetwork/1496.0.7 Darwin/23.5.0\r\n",
        "Accept: */*\r\n",
        "Accept-Charset: utf-8\r\n",
        "Accept-Language: en-us\r\n",
        "Connection: close\r\n",
        "\r\n",
        Body
    ]).

receive_response(Sock, Acc) ->
    case ssl:recv(Sock, 0) of
        {ok, Data} ->
            Acc1 = <<Acc/binary, Data/binary>>,
            case extract_body(Acc1) of
                {ok, Body} -> {ok, Body};
                incomplete -> receive_response(Sock, Acc1);
                {error, Reason} -> {error, Reason}
            end;
        {error, closed} ->
            extract_body(Acc);
        {error, Reason} ->
            {error, {recv_failed, Reason}}
    end.

extract_body(Data) ->
    case binary:match(Data, <<"\r\n\r\n">>) of
        {Pos, _Len} ->
            HeaderEnd = Pos + 4,
            Rest = binary:part(Data, HeaderEnd, byte_size(Data) - HeaderEnd),
            ContentLength = parse_content_length(Data, Pos),
            BodySize = byte_size(Rest),
            if
                ContentLength =:= undefined ->
                    {ok, Rest};
                BodySize >= ContentLength ->
                    <<Body:ContentLength/binary, _/binary>> = Rest,
                    {ok, Body};
                true ->
                    incomplete
            end;
        nomatch ->
            incomplete
    end.

parse_content_length(Data, HeadersEnd) ->
    HeaderBin = binary:part(Data, 0, HeadersEnd),
    case binary:match(HeaderBin, <<"Content-Length:">>) of
        {Pos, _} -> extract_cl_number(HeaderBin, Pos + 15);
        nomatch ->
            case binary:match(HeaderBin, <<"content-length:">>) of
                {Pos2, _} -> extract_cl_number(HeaderBin, Pos2 + 15);
                nomatch -> undefined
            end
    end.

extract_cl_number(Bin, Start) ->
    extract_cl_skip(Bin, Start, byte_size(Bin)).

extract_cl_skip(_Bin, Pos, Max) when Pos >= Max ->
    undefined;
extract_cl_skip(Bin, Pos, Max) ->
    <<_:Pos/binary, C:8, _/binary>> = Bin,
    if
        C >= $0, C =< $9 -> extract_cl_read(Bin, Pos, Max, 0);
        true -> extract_cl_skip(Bin, Pos + 1, Max)
    end.

extract_cl_read(_Bin, Pos, Max, Acc) when Pos >= Max -> Acc;
extract_cl_read(Bin, Pos, Max, Acc) ->
    <<_:Pos/binary, C:8, _/binary>> = Bin,
    if
        C >= $0, C =< $9 ->
            extract_cl_read(Bin, Pos + 1, Max, Acc * 10 + (C - $0));
        true -> Acc
    end.

format_bssid(BSSID) when byte_size(BSSID) =:= 6 ->
    <<A:8, B:8, C:8, D:8, E:8, F:8>> = BSSID,
    iolist_to_binary(
        io_lib:format("~2.16.0b:~2.16.0b:~2.16.0b:~2.16.0b:~2.16.0b:~2.16.0b",
                       [A, B, C, D, E, F])
    );
format_bssid(BSSID) when is_binary(BSSID) ->
    lowercase_bin(BSSID);
format_bssid(BSSID) when is_list(BSSID) ->
    list_to_binary([lower_char(C) || C <- BSSID]);
format_bssid(_) ->
    <<>>.

lowercase_bin(Bin) ->
    iolist_to_binary([lower_char(C) || <<C:8>> <= Bin]).

lower_char(C) when C >= $A, C =< $Z -> C + 32;
lower_char(C) -> C.

dec_registry() ->
    case erlang:get(wifi_scanner_geoloc_dec_registry) of
        undefined ->
            Dec = aprotobuf_decoder:transform_schemas(?REGISTRY),
            erlang:put(wifi_scanner_geoloc_dec_registry, Dec),
            Dec;
        Dec ->
            Dec
    end.
