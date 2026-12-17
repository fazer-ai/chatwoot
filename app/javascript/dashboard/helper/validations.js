import { INTERACTIVE_LIST_LIMITS } from 'dashboard/routes/dashboard/settings/automation/constants';
import { isValidTemplateMediaUrl } from 'dashboard/helper/templateHelper';

export const ATTRIBUTE_KEY_REQUIRED = 'ATTRIBUTE_KEY_REQUIRED';
export const FILTER_OPERATOR_REQUIRED = 'FILTER_OPERATOR_REQUIRED';
export const VALUE_REQUIRED = 'VALUE_REQUIRED';
export const VALUE_MUST_BE_BETWEEN_1_AND_998 =
  'VALUE_MUST_BE_BETWEEN_1_AND_998';
export const ACTION_PARAMETERS_REQUIRED = 'ACTION_PARAMETERS_REQUIRED';
export const ATLEAST_ONE_CONDITION_REQUIRED = 'ATLEAST_ONE_CONDITION_REQUIRED';
export const ATLEAST_ONE_ACTION_REQUIRED = 'ATLEAST_ONE_ACTION_REQUIRED';
export const INTERACTIVE_LIST_INCOMPLETE = 'INTERACTIVE_LIST_INCOMPLETE';
export const INTERACTIVE_LIST_TOO_LONG = 'INTERACTIVE_LIST_TOO_LONG';
export const INTERACTIVE_LIST_DUPLICATE_TITLES =
  'INTERACTIVE_LIST_DUPLICATE_TITLES';
export const INTERACTIVE_LIST_BUTTON_TEXT_FORMAT =
  'INTERACTIVE_LIST_BUTTON_TEXT_FORMAT';
export const WHATSAPP_TEMPLATE_INCOMPLETE = 'WHATSAPP_TEMPLATE_INCOMPLETE';

// WhatsApp refuses a list whose button label carries an emoji or Markdown, the same rule the API
// enforces. Keycaps and flags are emoji made of characters that are not pictographs on their own.
const BUTTON_TEXT_FORBIDDEN =
  /[\p{Extended_Pictographic}\p{Regional_Indicator}\u{FE0F}\u{20E3}*_~`]/u;

export const isEmptyValue = value => {
  if (value === null || value === undefined || value === '') {
    return true;
  }

  if (Array.isArray(value)) {
    return !value.length;
  }

  // We can safely check the type here as both the null value
  // and the array is ruled out earlier.
  if (typeof value === 'object') {
    return !Object.keys(value).length;
  }

  return false;
};
// ------------------------------------------------------------------
// ------------------------ Filter Validation -----------------------
// ------------------------------------------------------------------

/**
 * Validates a single filter for conversations or contacts.
 *
 * @param {Object} filter - The filter object to validate.
 * @param {string} filter.attribute_key - The key of the attribute to filter on.
 * @param {string} filter.filter_operator - The operator to use for filtering.
 * @param {string|number|Array} [filter.values] - The value(s) to filter by (required for most operators).
 *
 * @returns {string|null} An error message if validation fails, or null if validation passes.
 */
export const validateSingleFilter = filter => {
  if (!filter.attribute_key) {
    return ATTRIBUTE_KEY_REQUIRED;
  }

  if (!filter.filter_operator) {
    return FILTER_OPERATOR_REQUIRED;
  }

  const operatorRequiresValue = !['is_present', 'is_not_present'].includes(
    filter.filter_operator
  );

  if (operatorRequiresValue && isEmptyValue(filter.values)) {
    return VALUE_REQUIRED;
  }

  if (
    filter.filter_operator === 'days_before' &&
    (parseInt(filter.values, 10) <= 0 || parseInt(filter.values, 10) >= 999)
  ) {
    return VALUE_MUST_BE_BETWEEN_1_AND_998;
  }

  return null;
};

const isFilterCondition = filter =>
  !!filter && typeof filter === 'object' && !validateSingleFilter(filter);

/**
 * Parses conversation filters handed over through the `filters` URL query
 * (see the report drilldown "View all").
 *
 * @param {string} serializedFilters - JSON list of filter conditions.
 * @returns {Array|null} The conditions, or null when the value is not a non-empty list of valid conditions.
 */
export const parseRouteFilters = serializedFilters => {
  let filters;
  try {
    filters = JSON.parse(serializedFilters);
  } catch {
    return null;
  }

  return Array.isArray(filters) &&
    filters.length > 0 &&
    filters.every(isFilterCondition)
    ? filters
    : null;
};

// ------------------------------------------------------------------
// ---------------------- Automation Validation ---------------------
// ------------------------------------------------------------------

/**
 * Validates the basic fields of an automation object.
 *
 * @param {Object} automation - The automation object to validate.
 * @returns {Object} An object containing any validation errors.
 */
const validateBasicFields = automation => {
  const errors = {};
  const requiredFields = ['name', 'description', 'event_name'];

  requiredFields.forEach(field => {
    if (!automation[field]) {
      errors[field] = `${
        field.charAt(0).toUpperCase() + field.slice(1)
      } is required`;
    }
  });

  return errors;
};

/**
 * Validates the conditions of an automation object.
 *
 * @param {Array} conditions - The conditions to validate.
 * @returns {Object} An object containing any validation errors.
 */
export const validateConditions = conditions => {
  const errors = {};

  if (!conditions || conditions.length === 0) {
    errors.conditions = ATLEAST_ONE_CONDITION_REQUIRED;
    return errors;
  }

  conditions.forEach((condition, index) => {
    const error = validateSingleFilter(condition);
    if (error) {
      errors[`condition_${index}`] = error;
    }
  });

  return errors;
};

// Media headers need only a valid URL; every other template value must be filled in.
const isWhatsAppTemplateComplete = params => {
  const {
    header = {},
    body = {},
    buttons = [],
  } = params?.template_params?.processed_params ?? {};
  const headerValues =
    'media_url' in header ? [header.media_url] : Object.values(header);

  return (
    Boolean(params?.content) &&
    [...headerValues, ...Object.values(body)].every(Boolean) &&
    isValidTemplateMediaUrl(header.media_url) &&
    buttons.every(button => !button || button.parameter)
  );
};

/**
 * Validates the params of a send_interactive_list action against WhatsApp's limits, the same ones
 * the backend enforces.
 *
 * @param {Object} params - The action's params: body, button_text and items.
 * @returns {string|null} An error key, or null when the list is valid.
 */
/**
 * Counts characters the way the backend does (Unicode code points), so an emoji counts as one, not as
 * the two UTF-16 units `String#length` and a native `maxlength` see.
 *
 * @param {string} value - The text to measure.
 * @returns {number} The number of characters.
 */
export const countCharacters = value => Array.from(value || '').length;

const textOrEmpty = value => (typeof value === 'string' ? value : '');

const validateInteractiveList = params => {
  if (!params || typeof params !== 'object') return INTERACTIVE_LIST_INCOMPLETE;

  const body = textOrEmpty(params.body);
  const buttonText = textOrEmpty(params.button_text);
  const items = Array.isArray(params.items) ? params.items : [];
  const titles = items.map(item => textOrEmpty(item?.title).trim());

  if (
    !body.trim() ||
    !buttonText.trim() ||
    !items.length ||
    titles.some(title => !title)
  ) {
    return INTERACTIVE_LIST_INCOMPLETE;
  }

  const { MAX_BODY_LENGTH, MAX_BUTTON_TEXT_LENGTH, MAX_ITEMS } =
    INTERACTIVE_LIST_LIMITS;
  const tooLong =
    countCharacters(body) > MAX_BODY_LENGTH ||
    countCharacters(buttonText) > MAX_BUTTON_TEXT_LENGTH ||
    items.length > MAX_ITEMS ||
    titles.some(
      title => countCharacters(title) > INTERACTIVE_LIST_LIMITS.MAX_TITLE_LENGTH
    ) ||
    items.some(
      item =>
        countCharacters(textOrEmpty(item.description)) >
        INTERACTIVE_LIST_LIMITS.MAX_DESCRIPTION_LENGTH
    );
  if (tooLong) return INTERACTIVE_LIST_TOO_LONG;

  if (BUTTON_TEXT_FORBIDDEN.test(buttonText)) {
    return INTERACTIVE_LIST_BUTTON_TEXT_FORMAT;
  }

  // The reply comes back as the option title, compared without case.
  const lowered = titles.map(title => title.toLowerCase());
  if (new Set(lowered).size !== lowered.length) {
    return INTERACTIVE_LIST_DUPLICATE_TITLES;
  }

  return null;
};

/**
 * Validates a single action of an automation object.
 *
 * @param {Object} action - The action to validate.
 * @returns {string|null} An error message if validation fails, or null if validation passes.
 */
const validateSingleAction = action => {
  const noParamActions = [
    'mute_conversation',
    'snooze_conversation',
    'resolve_conversation',
    'remove_assigned_agent',
    'remove_assigned_team',
    'open_conversation',
    'pending_conversation',
  ];

  if (
    !noParamActions.includes(action.action_name) &&
    (!action.action_params || action.action_params.length === 0)
  ) {
    return ACTION_PARAMETERS_REQUIRED;
  }

  if (action.action_name === 'send_interactive_list') {
    return validateInteractiveList(action.action_params?.[0]);
  }

  if (action.action_name === 'create_scheduled_message') {
    const params = action.action_params?.[0];
    if (!params || typeof params !== 'object') {
      return ACTION_PARAMETERS_REQUIRED;
    }
    const hasContent = params.content?.trim?.();
    const hasAttachment = params.blob_id;
    const hasTemplateParams =
      params.template_params &&
      typeof params.template_params === 'object' &&
      !Array.isArray(params.template_params) &&
      Object.keys(params.template_params).length > 0;
    const hasDelay = params.delay_minutes && params.delay_minutes >= 1;
    if (!hasContent && !hasAttachment && !hasTemplateParams) {
      return ACTION_PARAMETERS_REQUIRED;
    }
    if (!hasDelay) {
      return ACTION_PARAMETERS_REQUIRED;
    }
  }

  if (
    action.action_name === 'send_whatsapp_template' &&
    !isWhatsAppTemplateComplete(action.action_params)
  ) {
    return WHATSAPP_TEMPLATE_INCOMPLETE;
  }

  return null;
};

/**
 * Validates the actions of an automation object.
 *
 * @param {Array} actions - The actions to validate.
 * @returns {Object} An object containing any validation errors.
 */
export const validateActions = actions => {
  if (!actions || actions.length === 0) {
    return { actions: ATLEAST_ONE_ACTION_REQUIRED };
  }

  return actions.reduce((errors, action, index) => {
    const error = validateSingleAction(action);
    if (error) {
      errors[`action_${index}`] = error;
    }
    return errors;
  }, {});
};

/**
 * Validates an automation object.
 *
 * @param {Object} automation - The automation object to validate.
 * @param {string} automation.name - The name of the automation.
 * @param {string} automation.description - The description of the automation.
 * @param {string} automation.event_name - The name of the event that triggers the automation.
 * @param {Array} automation.conditions - An array of condition objects for the automation.
 * @param {string} automation.conditions[].filter_operator - The operator for the condition.
 * @param {string|number} [automation.conditions[].values] - The value(s) for the condition.
 * @param {Array} automation.actions - An array of action objects for the automation.
 * @param {string} automation.actions[].action_name - The name of the action.
 * @param {Array} [automation.actions[].action_params] - The parameters for the action.
 *
 * @returns {Object} An object containing any validation errors.
 */
const isMonitorRequired = automation =>
  automation.event_name === 'monitor_matched' &&
  !automation.monitor_id &&
  !(
    automation.id &&
    !automation.active &&
    automation.monitor_availability === 'deleted'
  );

export const validateAutomation = automation => {
  const basicErrors = validateBasicFields(automation);
  const conditionErrors =
    automation.event_name === 'monitor_matched' && !automation.conditions.length
      ? {}
      : validateConditions(automation.conditions);
  const actionErrors = validateActions(automation.actions);
  const monitorErrors = isMonitorRequired(automation)
    ? { monitor_id: 'MONITOR_REQUIRED' }
    : {};

  return {
    ...basicErrors,
    ...conditionErrors,
    ...actionErrors,
    ...monitorErrors,
  };
};
