@echo off
setlocal
cd /d "%~dp0"

REM Regenerate protobuf code for game/msg.proto and apigrpc/apigrpc.proto.
REM The actual commands come from the //go:generate directives in:
REM   game/build.go     -> msg.pb.go
REM   apigrpc/build.go  -> apigrpc.pb.go / apigrpc_grpc.pb.go / apigrpc.pb.gw.go / apigrpc.swagger.json

echo ============================================================
echo  Generate protobuf: game/msg.proto + apigrpc/apigrpc.proto
echo ============================================================

where protoc >nul 2>nul
if errorlevel 1 goto :missing
where protoc-gen-go >nul 2>nul
if errorlevel 1 goto :missing
where protoc-gen-go-grpc >nul 2>nul
if errorlevel 1 goto :missing
where protoc-gen-grpc-gateway >nul 2>nul
if errorlevel 1 goto :missing
where protoc-gen-openapiv2 >nul 2>nul
if errorlevel 1 goto :missing

goto :generate

:missing
echo [ERROR] protoc or a protoc-gen-* plugin is not found in PATH.
echo Install the missing tools first, for example:
echo   go install google.golang.org/protobuf/cmd/protoc-gen-go@v1.36.8
echo   go install google.golang.org/grpc/cmd/protoc-gen-go-grpc@v1.5.1
echo   go install github.com/grpc-ecosystem/grpc-gateway/v2/protoc-gen-grpc-gateway@v2.27.2
echo   go install github.com/grpc-ecosystem/grpc-gateway/v2/protoc-gen-openapiv2@v2.27.2
exit /b 1

:generate
echo.
echo [1/2] go generate ./game
go generate ./game
if errorlevel 1 goto :fail

echo.
echo [2/2] go generate ./apigrpc
go generate ./apigrpc
if errorlevel 1 goto :fail

echo.
echo Done.
exit /b 0

:fail
echo.
echo [ERROR] protobuf generation failed.
exit /b 1
