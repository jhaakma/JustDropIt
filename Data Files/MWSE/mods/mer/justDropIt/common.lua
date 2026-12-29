local common = {}
local config = require("mer.justDropIt.config")

common.logger = require("logging.logger").new{
    moduleName = "Just Drop It",
    logLevel = config.mcmConfig.logLevel
}

return common