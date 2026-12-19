-module(compression_ffi).
-export([zlib_compress/1, zstd_compress/2, args/0]).

zlib_compress(Data) ->
    zlib:compress(Data).

%% zstd ships with OTP 28+ and returns iodata.
zstd_compress(Data, Level) ->
    iolist_to_binary(zstd:compress(Data, #{compressionLevel => Level})).

args() ->
    [unicode:characters_to_binary(A) || A <- init:get_plain_arguments()].
