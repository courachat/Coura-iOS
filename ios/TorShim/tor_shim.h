// The part of tor's embedding API COURA uses (tor's src/feature/api/tor_api.h), declared here so
// Swift can call it; the library itself is tor.xcframework from Tor.framework (iCepa), fetched by
// the CI with its checksum.
#pragma once
typedef struct tor_main_configuration_t tor_main_configuration_t;
tor_main_configuration_t *tor_main_configuration_new(void);
int tor_main_configuration_set_command_line(tor_main_configuration_t *cfg, int argc, char *argv[]);
int tor_run_main(const tor_main_configuration_t *cfg);
