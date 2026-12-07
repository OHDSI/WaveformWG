# Exercise 4, R track: effect of drug A vs comparator B on QTcF with the OHDSI CohortMethod package.
#
# The Python solution (ex4_effect_estimation.py) fits linear models to a continuous outcome. CohortMethod models
# events (logistic, Poisson, Cox), so here the outcome is a cohort: "QTcF >= 420 ms on an ECG of acceptable
# quality 12-72 h after the first dose". The ECG features come straight from waveform_feature; no MEASUREMENT rows
# are involved. The steps are:
#   1. load the CSV tables into a DuckDB database that looks like a CDM with the Waveform Extension
#   2. build the target, comparator and outcome cohorts from waveform_feature with SQL
#   3. extract covariates with FeatureExtraction, and the baseline QTcF with FeatureExtractionForExtensions
#   4. fit the propensity model, match, check balance, estimate the odds ratios
#   5. because CohortMethod has no linear model, estimate the continuous QTcF difference on the matched population
#
# Needs the packages in the ohdsi/gaia-core image (CohortMethod, FeatureExtraction, FeatureExtractionForExtensions,
# Capr, DatabaseConnector, duckdb) and data/derived/analytic_dataset.csv (written by ex4_effect_estimation.py).
# Run:  Rscript ex4_cohortmethod.R [path/to/syntheticData/qtc/data]
suppressPackageStartupMessages({
  library(DatabaseConnector)
  library(CohortMethod)
  library(FeatureExtraction)
  library(FeatureExtractionForExtensions)
})
args <- commandArgs(trailingOnly = TRUE)
dataDir <- normalizePath(if (length(args)) args[1] else "data")
dbFile <- file.path(tempdir(), "qtc_cdm.duckdb")

# Placeholder concept ids of this tutorial (see data/omop/concept.csv)
DRUG_A <- 2082599401; DRUG_B <- 2082599402
ALGO_FRIDERICIA <- 2082599203      # only QTcF carries this algorithm concept, which makes it usable as a feature id
LOW_QUALITY <- 2082499971
QTCF_EVENT_MS <- 420; QRS_NC_MS <- 90

# ---- 1. A DuckDB database with the tables from data/ -----------------------------------------------------------
connectionDetails <- createConnectionDetails(dbms = "duckdb", server = dbFile)
connection <- connect(connectionDetails)
on.exit(disconnect(connection), add = TRUE)
loadCsv <- function(table, file) {
  executeSql(connection, sprintf("CREATE TABLE %s AS SELECT * FROM read_csv_auto('%s', sample_size = -1)", table, file),
             progressBar = FALSE, reportOverallTime = FALSE)
}
for (t in c("person", "observation_period", "drug_exposure", "condition_occurrence", "measurement", "concept")) {
  loadCsv(t, file.path(dataDir, "omop", paste0(t, ".csv")))
}
for (t in c("waveform_occurrence", "waveform_feature")) loadCsv(t, file.path(dataDir, "waveform_extension", paste0(t, ".csv")))

# ---- 2. Cohorts from waveform_feature --------------------------------------------------------------------------
# Cohort 1 = first dose of A, 2 = first dose of B, 3 = outcome QTcF >= 420 ms, 4 = negative control QRS >= 90 ms.
# Both arms are restricted to persons with an acceptable-quality baseline ECG before the first dose and an
# acceptable-quality ECG 12-72 h after it, so that "no event" means "measured and below the threshold" (the same
# restriction as the Python solution).
executeSql(connection, sprintf("
CREATE TABLE ecg AS
SELECT wo.person_id, wo.waveform_occurrence_start_datetime AS ecg_datetime,
       MAX(CASE WHEN split_part(wf.algorithm_source_value, ':', 1) = 'ECG_QTCF_MS' THEN wf.value_as_number END) AS qtcf,
       MAX(CASE WHEN split_part(wf.algorithm_source_value, ':', 1) = 'ECG_QRS_MS'  THEN wf.value_as_number END) AS qrs,
       MAX(CASE WHEN wf.value_as_concept_id = %d THEN 1 ELSE 0 END) AS low_quality
FROM waveform_occurrence wo JOIN waveform_feature wf ON wf.waveform_occurrence_id = wo.waveform_occurrence_id
GROUP BY wo.person_id, wo.waveform_occurrence_id, wo.waveform_occurrence_start_datetime;

CREATE TABLE first_dose AS
SELECT person_id, MIN(drug_exposure_start_datetime) AS index_datetime,
       MAX(CASE WHEN drug_concept_id = %d THEN 1 ELSE 0 END) AS is_a
FROM drug_exposure WHERE drug_concept_id IN (%d, %d) GROUP BY person_id;

CREATE TABLE analysis_set AS
SELECT f.* FROM first_dose f
WHERE EXISTS (SELECT 1 FROM ecg e WHERE e.person_id = f.person_id AND e.low_quality = 0 AND e.ecg_datetime < f.index_datetime)
  AND EXISTS (SELECT 1 FROM ecg e WHERE e.person_id = f.person_id AND e.low_quality = 0
              AND e.ecg_datetime >= f.index_datetime + INTERVAL 12 HOUR AND e.ecg_datetime <= f.index_datetime + INTERVAL 72 HOUR);

CREATE TABLE cohort (cohort_definition_id INTEGER, subject_id BIGINT, cohort_start_date DATE, cohort_end_date DATE);
INSERT INTO cohort
SELECT CASE WHEN is_a = 1 THEN 1 ELSE 2 END, person_id, CAST(index_datetime AS DATE), CAST(index_datetime AS DATE) + 3 FROM analysis_set;
INSERT INTO cohort
SELECT 3, a.person_id, CAST(e.ecg_datetime AS DATE), CAST(e.ecg_datetime AS DATE)
FROM analysis_set a JOIN ecg e ON e.person_id = a.person_id AND e.low_quality = 0 AND e.qtcf >= %d
 AND e.ecg_datetime >= a.index_datetime + INTERVAL 12 HOUR AND e.ecg_datetime <= a.index_datetime + INTERVAL 72 HOUR;
INSERT INTO cohort
SELECT 4, a.person_id, CAST(e.ecg_datetime AS DATE), CAST(e.ecg_datetime AS DATE)
FROM analysis_set a JOIN ecg e ON e.person_id = a.person_id AND e.low_quality = 0 AND e.qrs >= %d
 AND e.ecg_datetime >= a.index_datetime + INTERVAL 12 HOUR AND e.ecg_datetime <= a.index_datetime + INTERVAL 72 HOUR;",
  LOW_QUALITY, DRUG_A, DRUG_A, DRUG_B, QTCF_EVENT_MS, QRS_NC_MS), progressBar = FALSE, reportOverallTime = FALSE)
print(querySql(connection, "SELECT cohort_definition_id AS cohort, COUNT(*) AS n, COUNT(DISTINCT subject_id) AS persons FROM cohort GROUP BY 1 ORDER BY 1"))

# ---- 3. Covariates ---------------------------------------------------------------------------------------------
# Standard covariates: sex, age, the three conditions any time before the first dose, and the last serum potassium.
# Baseline QTcF is read from waveform_feature with FeatureExtractionForExtensions: the table has no person_id or date,
# so it is joined through waveform_occurrence. The window is [-30, +1] days around the index DATE: ECGs are
# time-stamped, the baseline ECG is 1-6 h before the first dose on the same date, and the outcome ECG is 20+ h after
# a first dose given between 12:00 and 17:00, so the window includes the baseline ECG and never the outcome ECG.
standard <- createCovariateSettings(
  useDemographicsGender = TRUE, useDemographicsAge = TRUE,
  useConditionOccurrenceAnyTimePrior = TRUE,
  useMeasurementValueAnyTimePrior = TRUE
)
baselineQtcf <- createExtensionCovariateSettings(
  analysisId = 997,
  extensionDatabaseSchema = "main", extensionTableName = "waveform_feature",
  extensionFields = c("algorithm_concept_id", "value_as_number"),
  joinField = "person_id",
  covariateIdField = "algorithm_concept_id", covariateValueField = "value_as_number",
  dateField = "waveform_occurrence_start_datetime",
  parentTable = "waveform_occurrence", parentJoinField = "waveform_occurrence_id",
  conceptSet = list(Capr::cs(ALGO_FRIDERICIA, name = "Baseline QTcF (Fridericia)")),
  startDay = -30, endDay = 1,
  isBinary = FALSE, missingMeansZero = FALSE
)

cmData <- getDbCohortMethodData(
  connectionDetails = connectionDetails,
  cdmDatabaseSchema = "main",
  targetId = 1, comparatorId = 2, outcomeIds = c(3, 4),
  exposureDatabaseSchema = "main", exposureTable = "cohort",
  outcomeDatabaseSchema = "main", outcomeTable = "cohort",
  removeDuplicateSubjects = "keep first",
  firstExposureOnly = FALSE, washoutPeriod = 0, restrictToCommonPeriod = FALSE,
  covariateSettings = list(standard, baselineQtcf)
)
cat("\nCovariates in the model:\n")
print(as.data.frame(cmData$covariateRef)[, c("covariateId", "covariateName")], row.names = FALSE)

# Check the window: the extension covariate must equal the baseline QTcF of the SQL-built analytic table
analytic <- read.csv(file.path(dataDir, "derived", "analytic_dataset.csv"))
baseCov <- as.data.frame(cmData$covariates)
baseCov <- baseCov[baseCov$covariateId == ALGO_FRIDERICIA * 1000 + 997, c("rowId", "covariateValue")]
chk <- merge(merge(baseCov, as.data.frame(cmData$cohorts)[, c("rowId", "personId")], by = "rowId"),
             analytic[, c("person_id", "base_qtcf")], by.x = "personId", by.y = "person_id")
stopifnot(nrow(chk) == nrow(baseCov), all(abs(chk$covariateValue - chk$base_qtcf) < 1e-6))
cat(sprintf("Baseline QTcF covariate matches the SQL-built table for all %d persons\n", nrow(chk)))

# ---- 4. Propensity model, matching, outcome models -------------------------------------------------------------
studyPop <- createStudyPopulation(
  cohortMethodData = cmData, outcomeId = 3,
  removeSubjectsWithPriorOutcome = FALSE, minDaysAtRisk = 0,
  riskWindowStart = 0, startAnchor = "cohort start", riskWindowEnd = 3, endAnchor = "cohort start"
)
cat("\nAttrition\n"); print(getAttritionTable(studyPop))

# With 199 persons the cross-validated prior is unstable, so use a fixed, weakly regularizing prior
psPrior <- Cyclops::createPrior("normal", variance = 100, useCrossValidation = FALSE)
psControl <- Cyclops::createControl(maxIterations = 5000, noiseLevel = "silent")
ps <- createPs(cohortMethodData = cmData, population = studyPop, prior = psPrior, control = psControl)
cat(sprintf("\nPropensity model AUC: %.2f\n", computePsAuc(ps)))
matchedPop <- matchOnPs(ps, maxRatio = 1)
cat(sprintf("Matched pairs: %d\n", sum(matchedPop$treatment == 1)))
balance <- computeCovariateBalance(matchedPop, cmData)
cat(sprintf("Largest absolute standardized difference: before %.2f, after matching %.2f\n",
            max(abs(balance$beforeMatchingStdDiff), na.rm = TRUE), max(abs(balance$afterMatchingStdDiff), na.rm = TRUE)))
print(head(balance[order(-abs(balance$afterMatchingStdDiff)), c("covariateName", "beforeMatchingStdDiff", "afterMatchingStdDiff")], 5))


orOf <- function(model) with(model$outcomeModelTreatmentEstimate, c(estimate = unname(exp(logRr)), lower = unname(exp(logLb95)), upper = unname(exp(logUb95))))
fitAll <- function(outcomeId, label) {
  pop <- createStudyPopulation(cohortMethodData = cmData, outcomeId = outcomeId, removeSubjectsWithPriorOutcome = FALSE,
                               minDaysAtRisk = 0, riskWindowStart = 0, startAnchor = "cohort start",
                               riskWindowEnd = 3, endAnchor = "cohort start")
  psO <- createPs(cohortMethodData = cmData, population = pop, prior = psPrior, control = psControl)
  matched <- matchOnPs(psO, maxRatio = 1)
  crude <- fitOutcomeModel(population = pop, modelType = "logistic")
  adj <- fitOutcomeModel(population = matched, modelType = "logistic")
  events <- table(pop$treatment[pop$outcomeCount > 0])
  cat(sprintf("%s: events in comparator/target (crude) = %d/%d\n", label, events["0"], events["1"]))
  rbind(`Crude` = orOf(crude), `Matched on PS` = orOf(adj))
}
res_qtc <- fitAll(3, sprintf("Outcome QTcF >= %d ms", QTCF_EVENT_MS))
res_nc <- tryCatch(fitAll(4, sprintf("Negative control QRS >= %d ms", QRS_NC_MS)), error = function(e) {
  cat("Negative control not estimable:", conditionMessage(e), "\n"); NULL })
cat(sprintf("\nOdds ratio of QTcF >= %d ms, drug A vs B\n", QTCF_EVENT_MS)); print(round(res_qtc, 2))
if (!is.null(res_nc)) { cat(sprintf("\nNegative control: odds ratio of QRS >= %d ms\n", QRS_NC_MS)); print(round(res_nc, 2)) }

# ---- 5. The continuous outcome, on the matched population ------------------------------------------------------
# CohortMethod stops at events. The continuous QTcF at the outcome ECG comes from the same waveform_feature rows:
# join it to the matched population and compare the arms in the matched sample (the truth is 9.7 ms).
withOutcome <- function(pop) merge(merge(as.data.frame(pop)[, c("rowId", "treatment")], as.data.frame(cmData$cohorts)[, c("rowId", "personId")], by = "rowId"),
                                   analytic[, c("person_id", "out_qtcf")], by.x = "personId", by.y = "person_id")
m <- withOutcome(matchedPop)
crudeLm <- lm(out_qtcf ~ treatment, withOutcome(studyPop))
matchedLm <- lm(out_qtcf ~ treatment, m)
est <- function(fit) { ci <- confint(fit)["treatment", ]; c(effect_ms = unname(coef(fit)["treatment"]), lower = ci[[1]], upper = ci[[2]]) }
cont <- rbind(`Crude` = est(crudeLm), `Matched on PS` = est(matchedLm))
cat("\nMean QTcF difference at the outcome ECG, A minus B (ms)\n"); print(round(cont, 1))

out <- rbind(
  data.frame(outcome = sprintf("QTcF >= %d ms (OR)", QTCF_EVENT_MS), model = rownames(res_qtc), estimate = res_qtc[, 1], lower = res_qtc[, 2], upper = res_qtc[, 3]),
  if (!is.null(res_nc)) data.frame(outcome = sprintf("QRS >= %d ms (OR, negative control)", QRS_NC_MS), model = rownames(res_nc), estimate = res_nc[, 1], lower = res_nc[, 2], upper = res_nc[, 3]),
  data.frame(outcome = "QTcF difference (ms)", model = rownames(cont), estimate = cont[, 1], lower = cont[, 2], upper = cont[, 3])
)
write.csv(transform(out, estimate = round(estimate, 2), lower = round(lower, 2), upper = round(upper, 2)),
          file.path(dataDir, "derived", "cohortmethod_estimates.csv"), row.names = FALSE)
